(function () {
  "use strict";

  const LARGE_DOC_BYTES = 262144;
  const LARGE_DOC_BLOCKS = 1500;
  const SHADOW_SYNC_MS = 120;
  const UNDO_COALESCE_MS = 450;
  const MAX_HISTORY = 120;
  const MAX_LRU_NOTES = 16;

  const SLASH_ITEMS = [
    { id: "h1", label: "一级标题", hint: "# ", cmd: "h1" },
    { id: "h2", label: "二级标题", hint: "## ", cmd: "h2" },
    { id: "h3", label: "三级标题", hint: "### ", cmd: "h3" },
    { id: "task_list", label: "待办清单", hint: "- [ ]", cmd: "task_list" },
    { id: "bullet_list", label: "无序列表", hint: "- ", cmd: "bullet_list" },
    { id: "ordered_list", label: "有序列表", hint: "1. ", cmd: "ordered_list" },
    { id: "table", label: "表格 (3×3)", hint: "| | |", cmd: "table" },
    { id: "code_block", label: "代码块", hint: "```", cmd: "code_block" },
    { id: "math_block", label: "数学公式块", hint: "$$", cmd: "math_block" },
    { id: "mermaid", label: "Mermaid 流程图", hint: "mermaid", cmd: "mermaid" },
    { id: "quote", label: "引用块", hint: "> ", cmd: "quote" },
    { id: "hr", label: "分割线", hint: "---", cmd: "hr" },
    { id: "image", label: "插入本地图片…", hint: "IMG", cmd: "pick_image" }
  ];

  const dom = {
    app: document.getElementById("zw-app"),
    tierBanner: document.getElementById("zw-tier-banner"),
    tierText: document.getElementById("zw-tier-text"),
    tierForceRich: document.getElementById("zw-tier-force-rich"),
    tierDismiss: document.getElementById("zw-tier-dismiss"),
    scroll: document.getElementById("zw-scroll"),
    richRoot: document.getElementById("zw-rich-root"),
    sourceWrap: document.getElementById("zw-source-wrap"),
    sourceArea: document.getElementById("zw-source-area"),
    bubbleBar: document.getElementById("zw-bubble-bar"),
    tableBar: document.getElementById("zw-table-bar"),
    slashMenu: document.getElementById("zw-slash-menu"),
    popover: document.getElementById("zw-popover"),
    popoverTitle: document.getElementById("zw-popover-title"),
    popoverBody: document.getElementById("zw-popover-body"),
    popoverClose: document.getElementById("zw-popover-close"),
    popoverCancel: document.getElementById("zw-popover-cancel"),
    popoverApply: document.getElementById("zw-popover-apply"),
    lightbox: document.getElementById("zw-lightbox"),
    lightboxImg: document.getElementById("zw-lightbox-img"),
    lightboxCaption: document.getElementById("zw-lightbox-caption"),
    lightboxClose: document.getElementById("zw-lightbox-close")
  };

  const utf8Encoder = new TextEncoder();

  const state = {
    docSessionId: 0,
    noteKey: "",
    libraryId: "",
    loadGeneration: 0,
    mode: "rich",
    requestedMode: "rich",
    autoTiered: false,
    readOnly: false,
    headingNumbering: true,
    compact: false,
    composing: false,
    hasUserMutation: false,
    editSeq: 0,
    lineEnding: "\n",
    trailingNewline: false,
    originalMarkdown: "",
    blocks: [],
    nextBlockId: 1,
    activeBlockId: null,
    activeListItemIdx: 0,
    activeTablePos: null,
    savedRange: null,
    syncTimer: null,
    pendingFlush: false,
    history: [],
    historyIndex: -1,
    lastHistoryTime: 0,
    noteCache: new Map(),
    slash: { open: false, blockId: null, filter: "", selectedIndex: 0 },
    popoverAction: null,
    find: { query: "", caseSensitive: false, ranges: [], sourceOffsets: [], activeIndex: -1 },
    pendingReveal: null
  };

  function postHost(payload) {
    try {
      const json = JSON.stringify(payload);
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.zwNotes) {
        window.webkit.messageHandlers.zwNotes.postMessage(json);
      }
      if (typeof window.__zwNotesTestSink === "function") {
        window.__zwNotesTestSink(payload);
      }
    } catch (_) {}
  }

  function utf8Len(str) {
    return utf8Encoder.encode(str || "").length;
  }

  function escapeHtml(str) {
    return String(str || "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function newBlockId() {
    const id = "b" + state.nextBlockId;
    state.nextBlockId += 1;
    return id;
  }

  function isAssetRelativePath(src) {
    return /^assets\/[0-9a-f]{64}\.(?:png|jpg)$/.test(src || "");
  }

  function resolveImageUrl(src) {
    if (!src) return "";
    if (isAssetRelativePath(src) && state.libraryId) {
      return "zw-note-asset://" + encodeURIComponent(state.libraryId) + "/" + src;
    }
    return src;
  }

  function unresolveImageUrl(url, fallbackRel) {
    if (fallbackRel && isAssetRelativePath(fallbackRel)) return fallbackRel;
    if (!url) return "";
    const prefix = "zw-note-asset://";
    if (url.startsWith(prefix)) {
      const rest = url.slice(prefix.length);
      const slash = rest.indexOf("/");
      if (slash !== -1) return rest.slice(slash + 1);
    }
    return url;
  }

  // =========================================================================
  // Offline TeX -> MathML Core Compiler (macOS 13+ WebKit Native MathML)
  // =========================================================================
  const TEX_SYMBOLS = {
    alpha: "α", beta: "β", gamma: "γ", delta: "δ", epsilon: "ϵ", varepsilon: "ε",
    zeta: "ζ", eta: "η", theta: "θ", vartheta: "ϑ", iota: "ι", kappa: "κ",
    lambda: "λ", mu: "μ", nu: "ν", xi: "ξ", pi: "π", varpi: "ϖ", rho: "ρ",
    varrho: "ϱ", sigma: "σ", varsigma: "ς", tau: "τ", upsilon: "υ", phi: "ϕ",
    varphi: "φ", chi: "χ", psi: "ψ", omega: "ω",
    Gamma: "Γ", Delta: "Δ", Theta: "Θ", Lambda: "Λ", Xi: "Ξ", Pi: "Π",
    Sigma: "Σ", Upsilon: "Υ", Phi: "Φ", Psi: "Ψ", Omega: "Ω",
    infty: "∞", partial: "∂", nabla: "∇", forall: "∀", exists: "∃", nexists: "∄",
    emptyset: "∅", varnothing: "∅", ell: "ℓ", hbar: "ℏ", Re: "ℜ", Im: "ℑ",
    wp: "℘", aleph: "ℵ",
    pm: "±", mp: "∓", times: "×", div: "÷", cdot: "⋅", cdots: "⋯", ldots: "…",
    vdots: "⋮", ddots: "⋱", ast: "∗", star: "⋆", circ: "∘", bullet: "•",
    oplus: "⊕", ominus: "⊖", otimes: "⊗", oslash: "⊘", odot: "⊙",
    leq: "≤", le: "≤", geq: "≥", ge: "≥", neq: "≠", ne: "≠", approx: "≈",
    equiv: "≡", sim: "∼", simeq: "≃", cong: "≅", propto: "∝", ll: "≪", gg: "≫",
    in: "∈", notin: "∉", ni: "∋", subset: "⊂", supset: "⊃", subseteq: "⊆",
    supseteq: "⊇", cup: "∪", cap: "∩", setminus: "∖",
    land: "∧", wedge: "∧", lor: "∨", vee: "∨", lnot: "¬", neg: "¬",
    top: "⊤", bot: "⊥", perp: "⊥", parallel: "∥", mid: "∣",
    to: "→", rightarrow: "→", leftarrow: "←", leftrightarrow: "↔",
    Rightarrow: "⇒", Leftarrow: "⇐", Leftrightarrow: "⇔", iff: "⟺",
    mapsto: "↦", longrightarrow: "⟶", longleftarrow: "⟵",
    uparrow: "↑", downarrow: "↓", nearrow: "↗", searrow: "↘",
    sum: "∑", prod: "∏", coprod: "∐", int: "∫", iint: "∬", iiint: "∭", oint: "∮",
    bigcup: "⋃",bigcap: "⋂", bigoplus: "⊕", bigotimes: "⊗",
    langle: "⟨", rangle: "⟩", lceil: "⌈", rceil: "⌉", lfloor: "⌊", rfloor: "⌋",
    quad: "\u2003", qquad: "\u2003\u2003", ",": "\u2009", ";": "\u2004", ":": "\u2005", "!": ""
  };

  const TEX_FUNCTIONS = new Set([
    "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan",
    "sinh", "cosh", "tanh", "log", "ln", "lg", "exp", "lim", "sup", "inf",
    "min", "max", "arg", "det", "dim", "gcd", "hom", "ker", "deg", "Pr", "mod"
  ]);

  const TEX_ACCENTS = {
    hat: "^", widehat: "^", bar: "¯", overline: "¯", vec: "→",
    tilde: "~", widetilde: "~", dot: "˙", ddot: "¨", check: "ˇ", breve: "˘"
  };

  const DOUBLE_STRUCK = {
    C: "ℂ", H: "ℍ", N: "ℕ", P: "ℙ", Q: "ℚ", R: "ℝ", Z: "ℤ"
  };

  function texToMathML(texInput, displayMode) {
    const src = String(texInput || "").trim();
    if (!src) {
      return '<math xmlns="http://www.w3.org/1998/Math/MathML"' +
        (displayMode ? ' display="block"' : "") + '><mi>□</mi></math>';
    }
    let pos = 0;

    function skipSpaces() {
      while (pos < src.length && /\s/.test(src[pos])) pos++;
    }

    function readBracedRaw() {
      skipSpaces();
      if (src[pos] !== "{") return src[pos++] || "";
      pos++;
      let depth = 1;
      let out = "";
      while (pos < src.length && depth > 0) {
        const ch = src[pos++];
        if (ch === "\\" && pos < src.length) {
          out += ch + src[pos++];
          continue;
        }
        if (ch === "{") depth++;
        else if (ch === "}") {
          depth--;
          if (depth === 0) break;
        }
        if (depth > 0) out += ch;
      }
      return out;
    }

    function parseGroupOrAtom() {
      skipSpaces();
      if (pos >= src.length) return "<mrow></mrow>";
      if (src[pos] === "{") {
        pos++;
        const inner = parseExpr("}");
        if (src[pos] === "}") pos++;
        return "<mrow>" + inner + "</mrow>";
      }
      return parseSingleAtom();
    }

    function parseMatrixEnv(envName, body) {
      const rows = body.split(/\\\\/).map((r) => r.trim()).filter((r, i, arr) => r.length > 0 || i < arr.length - 1);
      const mtr = rows.map((row) => {
        const cells = row.split("&");
        return "<mtr>" + cells.map((cell) => "<mtd>" + compileSub(cell) + "</mtd>").join("") + "</mtr>";
      }).join("");
      const table = "<mtable>" + mtr + "</mtable>";
      if (envName === "pmatrix") return "<mrow><mo>(</mo>" + table + "<mo>)</mo></mrow>";
      if (envName === "bmatrix") return "<mrow><mo>[</mo>" + table + "<mo>]</mo></mrow>";
      if (envName === "Bmatrix") return "<mrow><mo>{</mo>" + table + "<mo>}</mo></mrow>";
      if (envName === "vmatrix") return "<mrow><mo>|</mo>" + table + "<mo>|</mo></mrow>";
      if (envName === "Vmatrix") return "<mrow><mo>‖</mo>" + table + "<mo>‖</mo></mrow>";
      if (envName === "cases") return '<mrow><mo>{</mo><mtable columnalign="left">' + mtr + "</mtable></mrow>";
      return table;
    }

    function compileSub(subTex) {
      const savedPos = pos;
      const innerHtml = texToMathMLInner(subTex);
      pos = savedPos;
      return innerHtml;
    }

    function parseSingleAtom() {
      skipSpaces();
      if (pos >= src.length) return "";
      const ch = src[pos];
      if (ch === "\\") {
        pos++;
        if (pos >= src.length) return "";
        if (!/[a-zA-Z]/.test(src[pos])) {
          const sym = src[pos++];
          if (Object.prototype.hasOwnProperty.call(TEX_SYMBOLS, sym)) {
            const v = TEX_SYMBOLS[sym];
            return v ? "<mspace width=\"0.22em\"/>" : "";
          }
          return "<mo>" + escapeHtml(sym) + "</mo>";
        }
        let cmd = "";
        while (pos < src.length && /[a-zA-Z]/.test(src[pos])) cmd += src[pos++];

        if (cmd === "frac" || cmd === "dfrac" || cmd === "tfrac") {
          const num = parseGroupOrAtom();
          const den = parseGroupOrAtom();
          return "<mfrac>" + num + den + "</mfrac>";
        }
        if (cmd === "sqrt") {
          skipSpaces();
          if (src[pos] === "[") {
            pos++;
            let deg = "";
            while (pos < src.length && src[pos] !== "]") deg += src[pos++];
            if (src[pos] === "]") pos++;
            const base = parseGroupOrAtom();
            return "<mroot>" + base + "<mrow>" + compileSub(deg) + "</mrow></mroot>";
          }
          return "<msqrt>" + parseGroupOrAtom() + "</msqrt>";
        }
        if (cmd === "text" || cmd === "textrm" || cmd === "operatorname") {
          const txt = readBracedRaw();
          return "<mtext>" + escapeHtml(txt) + "</mtext>";
        }
        if (cmd === "mathbf" || cmd === "boldsymbol" || cmd === "bm") {
          const txt = readBracedRaw();
          return '<mstyle mathvariant="bold">' + compileSub(txt) + "</mstyle>";
        }
        if (cmd === "mathrm") {
          const txt = readBracedRaw();
          return '<mi mathvariant="normal">' + escapeHtml(txt) + "</mi>";
        }
        if (cmd === "mathbb") {
          const txt = readBracedRaw().trim();
          if (DOUBLE_STRUCK[txt]) return "<mi>" + DOUBLE_STRUCK[txt] + "</mi>";
          return '<mi mathvariant="double-struck">' + escapeHtml(txt) + "</mi>";
        }
        if (cmd === "mathcal") {
          const txt = readBracedRaw().trim();
          return '<mi mathvariant="script">' + escapeHtml(txt) + "</mi>";
        }
        if (Object.prototype.hasOwnProperty.call(TEX_ACCENTS, cmd)) {
          const base = parseGroupOrAtom();
          return '<mover accent="true">' + base + "<mo>" + escapeHtml(TEX_ACCENTS[cmd]) + "</mo></mover>";
        }
        if (cmd === "overset") {
          const top = parseGroupOrAtom();
          const base = parseGroupOrAtom();
          return "<mover>" + base + top + "</mover>";
        }
        if (cmd === "underset") {
          const bot = parseGroupOrAtom();
          const base = parseGroupOrAtom();
          return "<munder>" + base + bot + "</munder>";
        }
        if (cmd === "left") {
          skipSpaces();
          let delim = src[pos++] || "(";
          if (delim === "\\" && pos < src.length) {
            let dcmd = "";
            while (pos < src.length && /[a-zA-Z{}]/.test(src[pos])) {
              dcmd += src[pos++];
              if (dcmd === "{" || dcmd === "}") break;
            }
            delim = TEX_SYMBOLS[dcmd] || dcmd;
          }
          const inner = parseExpr("\\right");
          let rdelim = ")";
          skipSpaces();
          if (pos < src.length) {
            rdelim = src[pos++];
            if (rdelim === "\\" && pos < src.length) {
              let dcmd = "";
              while (pos < src.length && /[a-zA-Z{}]/.test(src[pos])) {
                dcmd += src[pos++];
                if (dcmd === "{" || dcmd === "}") break;
              }
              rdelim = TEX_SYMBOLS[dcmd] || dcmd;
            }
          }
          const lHtml = delim === "." ? "" : '<mo stretchy="true">' + escapeHtml(delim) + "</mo>";
          const rHtml = rdelim === "." ? "" : '<mo stretchy="true">' + escapeHtml(rdelim) + "</mo>";
          return "<mrow>" + lHtml + inner + rHtml + "</mrow>";
        }
        if (cmd === "begin") {
          const env = readBracedRaw().trim();
          const endTag = "\\end{" + env + "}";
          const idx = src.indexOf(endTag, pos);
          let body = "";
          if (idx !== -1) {
            body = src.slice(pos, idx);
            pos = idx + endTag.length;
          } else {
            body = src.slice(pos);
            pos = src.length;
          }
          return parseMatrixEnv(env, body);
        }
        if (TEX_FUNCTIONS.has(cmd)) {
          return '<mi mathvariant="normal">' + escapeHtml(cmd) + "</mi>";
        }
        if (Object.prototype.hasOwnProperty.call(TEX_SYMBOLS, cmd)) {
          const sym = TEX_SYMBOLS[cmd];
          const isOp = /[±∓×÷⋅∗⋆∘⊕⊖⊗≤≥≠≈≡∼≃≅∝≪≫∈∉∋⊂⊃⊆⊇∪∩∖∧∨¬→←↔⇒⇐⇔⟺↦⟶⟵↑↓∑∏∐∫∬∭∮⋃⋂⟨⟩⌈⌉⌊⌋]/.test(sym);
          return isOp ? "<mo>" + escapeHtml(sym) + "</mo>" : "<mi>" + escapeHtml(sym) + "</mi>";
        }
        return "<mi>" + escapeHtml(cmd) + "</mi>";
      }

      if (/[0-9]/.test(ch)) {
        let num = "";
        while (pos < src.length && /[0-9.]/.test(src[pos])) num += src[pos++];
        return "<mn>" + escapeHtml(num) + "</mn>";
      }
      if (/[a-zA-Z]/.test(ch)) {
        pos++;
        return "<mi>" + escapeHtml(ch) + "</mi>";
      }
      pos++;
      return "<mo>" + escapeHtml(ch) + "</mo>";
    }

    function parseScriptedAtom() {
      let base = parseGroupOrAtom();
      if (!base) return "";
      let sub = null;
      let sup = null;
      while (pos < src.length) {
        skipSpaces();
        if (src[pos] === "_" && sub === null) {
          pos++;
          sub = parseGroupOrAtom();
        } else if (src[pos] === "^" && sup === null) {
          pos++;
          sup = parseGroupOrAtom();
        } else if (src[pos] === "'") {
          pos++;
          sup = sup ? "<mrow>" + sup + "<mo>′</mo></mrow>" : "<mo>′</mo>";
        } else {
          break;
        }
      }
      const isUnderOver = displayMode && /<mo>(?:∑|∏|∐|⋃|⋂)<\/mo>|<mi mathvariant="normal">lim<\/mi>/.test(base);
      if (sub !== null && sup !== null) {
        return isUnderOver
          ? "<munderover>" + base + sub + sup + "</munderover>"
          : "<msubsup>" + base + sub + sup + "</msubsup>";
      }
      if (sub !== null) {
        return isUnderOver ? "<munder>" + base + sub + "</munder>" : "<msub>" + base + sub + "</msub>";
      }
      if (sup !== null) {
        return isUnderOver ? "<mover>" + base + sup + "</mover>" : "<msup>" + base + sup + "</msup>";
      }
      return base;
    }

    function parseExpr(stopToken) {
      let out = "";
      while (pos < src.length) {
        skipSpaces();
        if (pos >= src.length) break;
        if (stopToken === "}" && src[pos] === "}") break;
        if (stopToken === "\\right" && src.startsWith("\\right", pos)) {
          pos += 6;
          break;
        }
        const before = pos;
        out += parseScriptedAtom();
        if (pos === before) pos++;
      }
      return out;
    }

    const inner = parseExpr(null);
    return '<math xmlns="http://www.w3.org/1998/Math/MathML"' +
      (displayMode ? ' display="block"' : "") + ">" + inner + "</math>";
  }

  function texToMathMLInner(texInput) {
    const html = texToMathML(texInput, false);
    const start = html.indexOf(">");
    const end = html.lastIndexOf("</math>");
    return (start !== -1 && end !== -1) ? html.slice(start + 1, end) : escapeHtml(texInput);
  }

  // =========================================================================
  // Offline Mermaid SVG Renderer (Flowchart / Graph & SequenceDiagram)
  // =========================================================================
  function renderMermaidSvg(source) {
    const lines = String(source || "")
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter((l) => l && !l.startsWith("%%"));
    if (lines.length === 0) {
      return '<div style="color:var(--zw-fg-muted);font-size:12px;">空 Mermaid 图表（切换到源码编辑）</div>';
    }
    const header = lines[0];
    if (/^sequenceDiagram\b/i.test(header)) {
      return renderSequenceSvg(lines.slice(1));
    }
    const dirMatch = header.match(/^(?:flowchart|graph)\s+(TD|TB|BT|LR|RL)?/i);
    const dir = dirMatch && dirMatch[1] ? dirMatch[1].toUpperCase() : "TD";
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
      return '<div style="color:var(--zw-fg-muted);font-size:12px;">暂未识别到流程图节点</div>';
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

    let svg = '<svg xmlns="http://www.w3.org/2000/svg" width="' + Math.round(width) +
      '" height="' + Math.round(height) + '" viewBox="0 0 ' + Math.round(width) + " " + Math.round(height) + '">';
    svg += '<defs><marker id="zw-arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">' +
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
      const marker = e.style === "--" ? "" : ' marker-end="url(#zw-arrow)"';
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
      return '<div style="color:var(--zw-fg-muted);font-size:12px;">暂未识别到时序图参与者</div>';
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

    let svg = '<svg xmlns="http://www.w3.org/2000/svg" width="' + width + '" height="' + height + '" viewBox="0 0 ' + width + " " + height + '">';
    svg += '<defs><marker id="zw-seq-arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">' +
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
        svg += '<path d="' + d + '" fill="none" stroke="var(--zw-accent)" stroke-width="1.5"' + dashed + ' marker-end="url(#zw-seq-arrow)"/>';
        svg += '<text x="' + (fromX + 42) + '" y="' + (y + 5) + '" font-size="11.5" fill="var(--zw-fg)">' + escapeHtml(m.text) + "</text>";
      } else {
        svg += '<line x1="' + fromX + '" y1="' + y + '" x2="' + toX + '" y2="' + y + '" stroke="var(--zw-accent)" stroke-width="1.5"' + dashed + ' marker-end="url(#zw-seq-arrow)"/>';
        svg += '<text x="' + ((fromX + toX) / 2) + '" y="' + (y - 6) + '" text-anchor="middle" font-size="11.5" fill="var(--zw-fg)">' + escapeHtml(m.text) + "</text>";
      }
    });

    svg += "</svg>";
    return svg;
  }

  // =========================================================================
  // Lightweight Syntax Highlighter for Code Blocks
  // =========================================================================
  const CODE_KEYWORDS = new Set([
    "const", "var", "let", "fn", "pub", "return", "if", "else", "while", "for",
    "switch", "break", "continue", "struct", "enum", "union", "error", "try",
    "catch", "defer", "errdefer", "orelse", "and", "or", "true", "false", "null",
    "undefined", "void", "import", "from", "export", "default", "class", "function",
    "async", "await", "def", "elif", "None", "True", "False", "impl", "trait",
    "match", "mut", "use", "mod", "package", "type", "interface", "go", "select",
    "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "GROUP", "ORDER", "BY"
  ]);

  function highlightCodeHtml(code) {
    const src = String(code || "");
    if (src.length > 32000) return escapeHtml(src);
    const tokenRe = /(\/\/[^\n]*|#[^\n]*|\/\*[\s\S]*?\*\/)|("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|\b(\d+(?:\.\d+)?)\b|\b([A-Za-z_@][A-Za-z0-9_]*)\b/g;
    let out = "";
    let last = 0;
    let m;
    while ((m = tokenRe.exec(src)) !== null) {
      if (m.index > last) out += escapeHtml(src.slice(last, m.index));
      if (m[1]) {
        out += '<span class="zw-tok-cmt">' + escapeHtml(m[1]) + "</span>";
      } else if (m[2]) {
        out += '<span class="zw-tok-str">' + escapeHtml(m[2]) + "</span>";
      } else if (m[3]) {
        out += '<span class="zw-tok-num">' + escapeHtml(m[3]) + "</span>";
      } else if (m[4]) {
        const word = m[4];
        const nextCh = src[tokenRe.lastIndex];
        if (word.startsWith("@") || CODE_KEYWORDS.has(word)) {
          out += '<span class="zw-tok-kw">' + escapeHtml(word) + "</span>";
        } else if (nextCh === "(") {
          out += '<span class="zw-tok-fn">' + escapeHtml(word) + "</span>";
        } else {
          out += escapeHtml(word);
        }
      }
      last = tokenRe.lastIndex;
    }
    if (last < src.length) out += escapeHtml(src.slice(last));
    return out;
  }

  // =========================================================================
  // Non-Destructive GFM Block & Inline Parser / Serializer
  // =========================================================================
  function splitTableRow(line) {
    let s = line.trim();
    if (s.startsWith("|")) s = s.slice(1);
    if (s.endsWith("|") && !s.endsWith("\\|")) s = s.slice(0, -1);
    const cells = [];
    let cur = "";
    for (let i = 0; i < s.length; i++) {
      if (s[i] === "\\" && i + 1 < s.length && s[i + 1] === "|") {
        cur += "|";
        i++;
      } else if (s[i] === "|") {
        cells.push(cur.trim());
        cur = "";
      } else {
        cur += s[i];
      }
    }
    cells.push(cur.trim());
    return cells;
  }

  function isTableDelimiterLine(line, expectedCols) {
    if (!line || line.indexOf("|") === -1) return null;
    const cells = splitTableRow(line);
    if (cells.length === 0 || (expectedCols && cells.length < 1)) return null;
    const aligns = [];
    for (const c of cells) {
      if (!/^:?-{2,}:?$/.test(c)) return null;
      const left = c.startsWith(":");
      const right = c.endsWith(":");
      aligns.push(left && right ? "center" : (right ? "right" : "left"));
    }
    return aligns;
  }

  function parseListLine(line) {
    const m = line.match(/^(\s*)([-*+]|\d+\.)\s+(.*)$/);
    if (!m) return null;
    const indentSpaces = m[1].replace(/\t/g, "  ").length;
    const indent = Math.min(6, Math.floor(indentSpaces / 2));
    const marker = m[2];
    const ordered = /\d+\./.test(marker);
    let body = m[3];
    const tm = body.match(/^\[([ xX])\]\s*(.*)$/);
    if (tm) {
      return { kind: "task", indent, checked: tm[1].toLowerCase() === "x", text: tm[2], marker: "-" };
    }
    return { kind: ordered ? "ordered" : "bullet", indent, checked: false, text: body, marker };
  }

  function parseStandaloneImage(line) {
    const trimmed = line.trim();
    const m = trimmed.match(/^!\[((?:\\.|[^\]])*)\]\(([^)\s]+)\)$/);
    if (!m) return null;
    return { alt: m[1], src: m[2] };
  }

  function parseMarkdownToBlocks(markdown) {
    const src = String(markdown || "");
    const crlfCount = (src.match(/\r\n/g) || []).length;
    const lfCount = (src.match(/(?<!\r)\n/g) || []).length;
    state.lineEnding = crlfCount > lfCount ? "\r\n" : "\n";
    state.trailingNewline = src.endsWith("\n");

    const normalized = src.replace(/\r\n/g, "\n");
    if (normalized.length === 0) {
      return [{
        id: newBlockId(),
        type: "paragraph",
        text: "",
        raw: "",
        dirty: false,
        startByte: 0,
        endByte: 0
      }];
    }

    const lines = normalized.split("\n");
    if (normalized.endsWith("\n")) lines.pop();

    const lineOffsets = [];
    let byteCursor = 0;
    for (let i = 0; i < lines.length; i++) {
      const len = utf8Len(lines[i]);
      lineOffsets.push({ start: byteCursor, end: byteCursor + len });
      byteCursor += len + 1;
    }

    const blocks = [];
    let i = 0;

    function sliceRaw(startLine, endLineExclusive) {
      return lines.slice(startLine, endLineExclusive).join(state.lineEnding);
    }

    while (i < lines.length) {
      const line = lines[i];

      if (line.trim() === "") {
        i++;
        continue;
      }

      const blockStart = i;
      const startByte = lineOffsets[blockStart].start;

      // 1. Fenced Code or Mermaid Block
      const fenceMatch = line.match(/^ {0,3}(`{3,}|~{3,})([^`]*)$/);
      if (fenceMatch) {
        const fenceChar = fenceMatch[1][0];
        const fenceLen = fenceMatch[1].length;
        const lang = fenceMatch[2].trim();
        i++;
        const codeLines = [];
        while (i < lines.length) {
          const closeRe = new RegExp("^ {0,3}" + fenceChar + "{" + fenceLen + ",}\\s*$");
          if (closeRe.test(lines[i])) {
            i++;
            break;
          }
          codeLines.push(lines[i]);
          i++;
        }
        const code = codeLines.join("\n");
        const isMermaid = lang.toLowerCase() === "mermaid";
        blocks.push({
          id: newBlockId(),
          type: isMermaid ? "mermaid" : "code",
          lang: isMermaid ? "mermaid" : lang,
          code,
          wrap: false,
          folded: false,
          viewMode: "preview",
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 2. Display Math Block ($$ ... $$)
      const singleMath = line.trim().match(/^\$\$(.+)\$\$$/);
      if (singleMath && line.trim() !== "$$$$") {
        i++;
        blocks.push({
          id: newBlockId(),
          type: "math",
          tex: singleMath[1].trim(),
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }
      if (/^ {0,3}\$\$\s*$/.test(line)) {
        i++;
        const texLines = [];
        while (i < lines.length && !/^ {0,3}\$\$\s*$/.test(lines[i])) {
          texLines.push(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        blocks.push({
          id: newBlockId(),
          type: "math",
          tex: texLines.join("\n").trim(),
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 3. HTML Comment Block (<!-- ... -->)
      if (/^ {0,3}<!--/.test(line)) {
        const cLines = [line];
        i++;
        if (line.indexOf("-->") === -1) {
          while (i < lines.length) {
            cLines.push(lines[i]);
            if (lines[i].indexOf("-->") !== -1) {
              i++;
              break;
            }
            i++;
          }
        }
        blocks.push({
          id: newBlockId(),
          type: "comment",
          text: cLines.join("\n"),
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 4. ATX Heading
      const headingMatch = line.match(/^ {0,3}(#{1,6})\s+(.*?)(?:\s+#+\s*)?$/);
      if (headingMatch) {
        i++;
        blocks.push({
          id: newBlockId(),
          type: "heading",
          level: headingMatch[1].length,
          text: headingMatch[2],
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 5. Horizontal Rule
      if (/^ {0,3}(?:-\s*-\s*-[-\s]*|\*\s*\*\s*\*[\*\s]*|_\s*_\s*_[_\s]*)$/.test(line)) {
        i++;
        blocks.push({
          id: newBlockId(),
          type: "hr",
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 6. Standalone Image
      const imgInfo = parseStandaloneImage(line);
      if (imgInfo) {
        i++;
        blocks.push({
          id: newBlockId(),
          type: "image",
          alt: imgInfo.alt,
          src: imgInfo.src,
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 7. GFM Table
      if (line.indexOf("|") !== -1 && i + 1 < lines.length) {
        const headerCells = splitTableRow(line);
        const aligns = isTableDelimiterLine(lines[i + 1], headerCells.length);
        if (aligns && headerCells.length >= 1) {
          const colCount = Math.max(headerCells.length, aligns.length);
          const normAligns = [];
          for (let c = 0; c < colCount; c++) normAligns.push(aligns[c] || "left");
          const normHeaders = [];
          for (let c = 0; c < colCount; c++) normHeaders.push(headerCells[c] || "");
          i += 2;
          const rows = [];
          while (i < lines.length && lines[i].trim() !== "" && lines[i].indexOf("|") !== -1) {
            const rCells = splitTableRow(lines[i]);
            const row = [];
            for (let c = 0; c < colCount; c++) row.push(rCells[c] || "");
            rows.push(row);
            i++;
          }
          if (rows.length === 0) {
            const emptyRow = [];
            for (let c = 0; c < colCount; c++) emptyRow.push("");
            rows.push(emptyRow);
          }
          blocks.push({
            id: newBlockId(),
            type: "table",
            headers: normHeaders,
            aligns: normAligns,
            rows,
            raw: sliceRaw(blockStart, i),
            dirty: false,
            startByte,
            endByte: lineOffsets[i - 1].end
          });
          continue;
        }
      }

      // 8. Blockquote
      if (/^ {0,3}>/.test(line)) {
        const qLines = [];
        while (i < lines.length && /^ {0,3}>/.test(lines[i])) {
          qLines.push(lines[i].replace(/^ {0,3}>\s?/, ""));
          i++;
        }
        blocks.push({
          id: newBlockId(),
          type: "quote",
          text: qLines.join("\n"),
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 9. List (Bullet / Ordered / Task)
      const firstList = parseListLine(line);
      if (firstList) {
        const items = [];
        while (i < lines.length) {
          const parsed = parseListLine(lines[i]);
          if (!parsed) break;
          items.push(parsed);
          i++;
        }
        blocks.push({
          id: newBlockId(),
          type: "list",
          listKind: firstList.kind,
          items,
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      // 10. Setext Heading or Paragraph
      if (i + 1 < lines.length && /^ {0,3}(?:=+|-+)\s*$/.test(lines[i + 1]) && line.trim().length > 0) {
        const level = lines[i + 1].trim()[0] === "=" ? 1 : 2;
        i += 2;
        blocks.push({
          id: newBlockId(),
          type: "heading",
          level,
          text: line.trim(),
          raw: sliceRaw(blockStart, i),
          dirty: false,
          startByte,
          endByte: lineOffsets[i - 1].end
        });
        continue;
      }

      const pLines = [];
      while (i < lines.length) {
        const cur = lines[i];
        if (cur.trim() === "") break;
        if (i > blockStart) {
          if (/^ {0,3}(?:`{3,}|~{3,}|#{1,6}\s|>\s?|\$\$|<!--)/.test(cur)) break;
          if (/^ {0,3}(?:-\s*-\s*-[-\s]*|\*\s*\*\s*\*[\*\s]*|_\s*_\s*_[_\s]*)$/.test(cur)) break;
          if (parseListLine(cur)) break;
          if (parseStandaloneImage(cur)) break;
          if (cur.indexOf("|") !== -1 && i + 1 < lines.length && isTableDelimiterLine(lines[i + 1], splitTableRow(cur).length)) break;
        }
        pLines.push(cur);
        i++;
      }
      blocks.push({
        id: newBlockId(),
        type: "paragraph",
        text: pLines.join("\n"),
        raw: sliceRaw(blockStart, i),
        dirty: false,
        startByte,
        endByte: lineOffsets[i - 1].end
      });
    }

    if (blocks.length === 0) {
      blocks.push({
        id: newBlockId(),
        type: "paragraph",
        text: "",
        raw: "",
        dirty: false,
        startByte: 0,
        endByte: 0
      });
    }
    return blocks;
  }

  function escapeTableCell(str) {
    return String(str || "").replace(/\r?\n/g, " ").replace(/\|/g, "\\|").trim();
  }

  function serializeSingleBlock(block) {
    if (!block.dirty && typeof block.raw === "string") {
      return block.raw;
    }
    const nl = state.lineEnding;
    switch (block.type) {
      case "heading": {
        const lvl = Math.max(1, Math.min(6, block.level || 1));
        return "#".repeat(lvl) + " " + (block.text || "").replace(/\r?\n/g, " ").trim();
      }
      case "paragraph":
        return (block.text || "").replace(/\r?\n/g, nl);
      case "quote":
        return String(block.text || "")
          .split(/\r?\n/)
          .map((l) => (l.length ? "> " + l : ">"))
          .join(nl);
      case "hr":
        return "---";
      case "comment":
        return block.text || block.raw || "";
      case "image":
        return "![" + (block.alt || "") + "](" + (block.src || "") + ")";
      case "math":
        return "$$" + nl + (block.tex || "") + nl + "$$";
      case "mermaid":
        return "```mermaid" + nl + (block.code || "") + nl + "```";
      case "code": {
        const fence = (block.code || "").indexOf("```") !== -1 ? "~~~~" : "```";
        return fence + (block.lang || "") + nl + (block.code || "") + nl + fence;
      }
      case "list": {
        const counters = [0, 0, 0, 0, 0, 0, 0];
        return (block.items || []).map((item) => {
          const ind = Math.max(0, Math.min(6, item.indent || 0));
          const pad = "  ".repeat(ind);
          for (let k = ind + 1; k < counters.length; k++) counters[k] = 0;
          if (item.kind === "task") {
            return pad + "- [" + (item.checked ? "x" : " ") + "] " + (item.text || "");
          }
          if (item.kind === "ordered") {
            counters[ind] += 1;
            return pad + counters[ind] + ". " + (item.text || "");
          }
          const bullet = item.marker && /^[-*+]$/.test(item.marker) ? item.marker : "-";
          return pad + bullet + " " + (item.text || "");
        }).join(nl);
      }
      case "table": {
        const cols = Math.max(1, (block.headers || []).length);
        const hRow = "| " + block.headers.map((h) => escapeTableCell(h) || " ").join(" | ") + " |";
        const dRow = "| " + (block.aligns || []).slice(0, cols).map((a) => {
          if (a === "center") return ":---:";
          if (a === "right") return "---:";
          return ":---";
        }).join(" | ") + " |";
        const bRows = (block.rows || []).map((r) => {
          const cells = [];
          for (let c = 0; c < cols; c++) cells.push(escapeTableCell(r[c] || ""));
          return "| " + cells.join(" | ") + " |";
        });
        return [hRow, dRow].concat(bRows).join(nl);
      }
      default:
        return block.raw || "";
    }
  }

  function serializeDocument() {
    if (state.mode === "source") {
      return dom.sourceArea.value;
    }
    if (!state.hasUserMutation) {
      return state.originalMarkdown;
    }
    const nl = state.lineEnding;
    const allClean = state.blocks.every((b) => !b.dirty);
    if (allClean) return state.originalMarkdown;

    const parts = [];
    for (let i = 0; i < state.blocks.length; i++) {
      const s = serializeSingleBlock(state.blocks[i]);
      parts.push(s);
    }
    let joined = parts.filter((p, idx) => !(state.blocks.length === 1 && idx === 0 && p === "")).join(nl + nl);
    if (state.trailingNewline && joined.length > 0 && !joined.endsWith(nl)) {
      joined += nl;
    }
    return joined;
  }

  // =========================================================================
  // Inline Markdown <-> Rich HTML Conversion
  // =========================================================================
  function renderInlineMarkdownToHtml(md) {
    const src = String(md || "");
    if (!src) return "";
    let out = "";
    let i = 0;

    while (i < src.length) {
      // Escape backslash
      if (src[i] === "\\" && i + 1 < src.length && /[\\`*_{}\[\]()#+\-.!|$~]/.test(src[i + 1])) {
        out += escapeHtml(src[i + 1]);
        i += 2;
        continue;
      }
      // Line break
      if (src[i] === "\n") {
        out += "<br>";
        i++;
        continue;
      }
      // Inline Code `...`
      if (src[i] === "`") {
        let ticks = 1;
        while (i + ticks < src.length && src[i + ticks] === "`") ticks++;
        const delim = "`".repeat(ticks);
        const close = src.indexOf(delim, i + ticks);
        if (close !== -1) {
          const codeText = src.slice(i + ticks, close);
          out += '<code class="zw-inline-code">' + escapeHtml(codeText) + "</code>";
          i = close + ticks;
          continue;
        }
      }
      // Inline Math $...$
      if (src[i] === "$" && src[i + 1] !== "$") {
        let close = i + 1;
        let found = -1;
        while (close < src.length) {
          if (src[close] === "\\" && close + 1 < src.length) {
            close += 2;
            continue;
          }
          if (src[close] === "\n") break;
          if (src[close] === "$") {
            found = close;
            break;
          }
          close++;
        }
        if (found !== -1 && found > i + 1) {
          const tex = src.slice(i + 1, found).trim();
          if (tex.length > 0 && !/^\d/.test(tex)) {
            out += '<span class="zw-math-inline" contenteditable="false" data-tex="' +
              escapeHtml(tex) + '">' + texToMathML(tex, false) + "</span>";
            i = found + 1;
            continue;
          } else if (tex.length > 0 && /[\\^_=+\-*/]/.test(tex)) {
            out += '<span class="zw-math-inline" contenteditable="false" data-tex="' +
              escapeHtml(tex) + '">' + texToMathML(tex, false) + "</span>";
            i = found + 1;
            continue;
          }
        }
      }
      // Inline Image ![alt](url)
      if (src.startsWith("![", i)) {
        const rest = src.slice(i);
        const im = rest.match(/^!\[([^\]]*)\]\(([^)\s]+)\)/);
        if (im) {
          const resolved = resolveImageUrl(im[2]);
          out += '<img class="zw-inline-img" src="' + escapeHtml(resolved) +
            '" alt="' + escapeHtml(im[1]) + '" data-rel="' + escapeHtml(im[2]) +
            '" style="max-height:1.8em;vertical-align:middle;border-radius:4px;">';
          i += im[0].length;
          continue;
        }
      }
      // Link [label](url)
      if (src[i] === "[") {
        const rest = src.slice(i);
        const lm = rest.match(/^\[([^\]]+)\]\(([^)\s]+)\)/);
        if (lm) {
          out += '<a class="zw-link" href="' + escapeHtml(lm[2]) + '" data-href="' +
            escapeHtml(lm[2]) + '">' + renderInlineMarkdownToHtml(lm[1]) + "</a>";
          i += lm[0].length;
          continue;
        }
      }
      // Bold + Italic ***...***
      if (src.startsWith("***", i)) {
        const close = src.indexOf("***", i + 3);
        if (close !== -1 && close > i + 3) {
          out += "<strong><em>" + renderInlineMarkdownToHtml(src.slice(i + 3, close)) + "</em></strong>";
          i = close + 3;
          continue;
        }
      }
      // Bold **...** or __...__
      if (src.startsWith("**", i) || src.startsWith("__", i)) {
        const delim = src.slice(i, i + 2);
        const close = src.indexOf(delim, i + 2);
        if (close !== -1 && close > i + 2) {
          out += "<strong>" + renderInlineMarkdownToHtml(src.slice(i + 2, close)) + "</strong>";
          i = close + 2;
          continue;
        }
      }
      // Strikethrough ~~...~~
      if (src.startsWith("~~", i)) {
        const close = src.indexOf("~~", i + 2);
        if (close !== -1 && close > i + 2) {
          out += "<del>" + renderInlineMarkdownToHtml(src.slice(i + 2, close)) + "</del>";
          i = close + 2;
          continue;
        }
      }
      // Italic *...*
      if (src[i] === "*" && src[i + 1] !== " " && src[i + 1] !== "*") {
        const close = src.indexOf("*", i + 1);
        if (close !== -1 && close > i + 1 && src[close - 1] !== " ") {
          out += "<em>" + renderInlineMarkdownToHtml(src.slice(i + 1, close)) + "</em>";
          i = close + 1;
          continue;
        }
      }
      out += escapeHtml(src[i]);
      i++;
    }
    return out;
  }

  function domNodeToInlineMarkdown(root) {
    let out = "";
    const children = root.childNodes;
    for (let i = 0; i < children.length; i++) {
      const node = children[i];
      if (node.nodeType === Node.TEXT_NODE) {
        out += node.nodeValue.replace(/\u00A0/g, " ").replace(/\u200B/g, "");
        continue;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) continue;
      const tag = node.tagName.toLowerCase();
      if (tag === "br") {
        // Ignore trailing solitary <br> added by contenteditable
        if (i < children.length - 1) out += "\n";
        continue;
      }
      if (node.classList.contains("zw-math-inline")) {
        const tex = node.getAttribute("data-tex") || "";
        out += "$" + tex + "$";
        continue;
      }
      if (tag === "code") {
        const c = (node.textContent || "").replace(/\u200B/g, "");
        const wrap = c.indexOf("`") !== -1 ? "`` " + c + " ``" : "`" + c + "`";
        out += wrap;
        continue;
      }
      if (tag === "strong" || tag === "b") {
        const inner = domNodeToInlineMarkdown(node);
        out += inner ? "**" + inner + "**" : "";
        continue;
      }
      if (tag === "em" || tag === "i") {
        const inner = domNodeToInlineMarkdown(node);
        out += inner ? "*" + inner + "*" : "";
        continue;
      }
      if (tag === "del" || tag === "s" || tag === "strike") {
        const inner = domNodeToInlineMarkdown(node);
        out += inner ? "~~" + inner + "~~" : "";
        continue;
      }
      if (tag === "a") {
        const href = node.getAttribute("data-href") || node.getAttribute("href") || "";
        const inner = domNodeToInlineMarkdown(node) || href;
        out += "[" + inner + "](" + href + ")";
        continue;
      }
      if (tag === "img") {
        const rel = unresolveImageUrl(node.getAttribute("src"), node.getAttribute("data-rel"));
        const alt = node.getAttribute("alt") || "";
        out += "![" + alt + "](" + rel + ")";
        continue;
      }
      if (tag === "div" || tag === "p") {
        const inner = domNodeToInlineMarkdown(node);
        if (out && !out.endsWith("\n")) out += "\n";
        out += inner;
        continue;
      }
      out += domNodeToInlineMarkdown(node);
    }
    return out;
  }

  // =========================================================================
  // Rich DOM Renderer
  // =========================================================================
  function isEditableNow() {
    return !state.readOnly && state.mode === "rich";
  }

  function computeHeadingNumbers() {
    const counters = [0, 0, 0, 0, 0, 0];
    const outline = [];
    let byteCursor = 0;
    const nlLen = state.lineEnding.length;

    state.blocks.forEach((b, idx) => {
      const serialized = serializeSingleBlock(b);
      const bByteLen = utf8Len(serialized);
      if (b.type === "heading") {
        const lvl = Math.max(1, Math.min(6, b.level || 1));
        counters[lvl - 1] += 1;
        for (let k = lvl; k < 6; k++) counters[k] = 0;
        const parts = [];
        for (let k = 0; k < lvl; k++) {
          if (counters[k] > 0 || k === lvl - 1) parts.push(counters[k] || 1);
        }
        const num = parts.join(".");
        b._headingNumber = num;
        outline.push({
          level: lvl,
          text: (b.text || "").trim(),
          number: num,
          block_index: idx,
          byte_offset: byteCursor
        });
      }
      byteCursor += bByteLen + nlLen * 2;
    });
    return outline;
  }

  function refreshHeadingNumbersAndOutline() {
    const outline = computeHeadingNumbers();
    for (const b of state.blocks) {
      if (b.type === "heading") {
        const el = dom.richRoot.querySelector('[data-block-id="' + b.id + '"] .zw-h');
        if (el) {
          if (b._headingNumber) el.setAttribute("data-hnum", b._headingNumber);
          else el.removeAttribute("data-hnum");
        }
      }
    }
    postHost({
      type: "outline_changed",
      doc_session_id: state.docSessionId,
      headings: outline
    });
  }

  function buildBlockElement(block) {
    const editable = isEditableNow();
    const wrap = document.createElement("div");
    wrap.className = "zw-block";
    wrap.setAttribute("data-block-id", block.id);
    wrap.setAttribute("data-block-type", block.type);

    switch (block.type) {
      case "heading": {
        const lvl = Math.max(1, Math.min(6, block.level || 1));
        const h = document.createElement("h" + lvl);
        h.className = "zw-h zw-editable";
        h.contentEditable = editable ? "true" : "false";
        h.setAttribute("data-placeholder", "标题 " + lvl);
        if (block._headingNumber) h.setAttribute("data-hnum", block._headingNumber);
        h.innerHTML = renderInlineMarkdownToHtml(block.text);
        wrap.appendChild(h);
        break;
      }
      case "paragraph": {
        const p = document.createElement("p");
        p.className = "zw-p zw-editable";
        p.contentEditable = editable ? "true" : "false";
        if (state.blocks.length === 1 && !block.text) {
          p.setAttribute("data-placeholder", "输入正文，键入 / 唤出命令菜单…");
        }
        p.innerHTML = renderInlineMarkdownToHtml(block.text);
        wrap.appendChild(p);
        break;
      }
      case "quote": {
        const q = document.createElement("blockquote");
        q.className = "zw-quote zw-editable";
        q.contentEditable = editable ? "true" : "false";
        q.setAttribute("data-placeholder", "引用内容…");
        q.innerHTML = renderInlineMarkdownToHtml(block.text);
        wrap.appendChild(q);
        break;
      }
      case "hr": {
        const hrBox = document.createElement("div");
        hrBox.className = "zw-hr-wrap";
        hrBox.tabIndex = 0;
        const hr = document.createElement("hr");
        hr.className = "zw-hr";
        hrBox.appendChild(hr);
        wrap.appendChild(hrBox);
        break;
      }
      case "comment": {
        const c = document.createElement("div");
        c.className = "zw-comment-block";
        c.textContent = block.text;
        wrap.appendChild(c);
        break;
      }
      case "list": {
        const ul = document.createElement("div");
        ul.className = "zw-list";
        const counters = [0, 0, 0, 0, 0, 0, 0];
        (block.items || []).forEach((item, idx) => {
          const ind = Math.max(0, Math.min(6, item.indent || 0));
          for (let k = ind + 1; k < counters.length; k++) counters[k] = 0;
          const li = document.createElement("div");
          li.className = "zw-list-item zw-list-" + item.kind;
          li.style.setProperty("--zw-indent", String(ind));
          li.setAttribute("data-item-idx", String(idx));
          if (item.kind === "task") {
            li.setAttribute("data-checked", item.checked ? "true" : "false");
            const cb = document.createElement("input");
            cb.type = "checkbox";
            cb.className = "zw-task-check";
            cb.checked = !!item.checked;
            cb.disabled = state.readOnly;
            cb.addEventListener("change", () => {
              if (state.readOnly) return;
              pushHistorySnapshot(true);
              item.checked = cb.checked;
              li.setAttribute("data-checked", cb.checked ? "true" : "false");
              markBlockDirty(block);
            });
            li.appendChild(cb);
          } else {
            const marker = document.createElement("span");
            marker.className = "zw-list-marker";
            if (item.kind === "ordered") {
              counters[ind] += 1;
              marker.textContent = counters[ind] + ".";
            } else {
              marker.textContent = "•";
            }
            li.appendChild(marker);
          }
          const body = document.createElement("div");
          body.className = "zw-list-body zw-editable";
          body.contentEditable = editable ? "true" : "false";
          body.setAttribute("data-item-idx", String(idx));
          body.innerHTML = renderInlineMarkdownToHtml(item.text);
          li.appendChild(body);
          ul.appendChild(li);
        });
        wrap.appendChild(ul);
        break;
      }
      case "table": {
        const tw = document.createElement("div");
        tw.className = "zw-table-wrap";
        const tbl = document.createElement("table");
        tbl.className = "zw-table";

        const thead = document.createElement("thead");
        const htr = document.createElement("tr");
        (block.headers || []).forEach((hText, ci) => {
          const th = document.createElement("th");
          th.style.textAlign = (block.aligns && block.aligns[ci]) || "left";
          const cell = document.createElement("div");
          cell.className = "zw-table-cell";
          cell.contentEditable = editable ? "true" : "false";
          cell.setAttribute("data-row", "-1");
          cell.setAttribute("data-col", String(ci));
          cell.innerHTML = renderInlineMarkdownToHtml(hText);
          th.appendChild(cell);
          htr.appendChild(th);
        });
        thead.appendChild(htr);
        tbl.appendChild(thead);

        const tbody = document.createElement("tbody");
        (block.rows || []).forEach((row, ri) => {
          const tr = document.createElement("tr");
          for (let ci = 0; ci < block.headers.length; ci++) {
            const td = document.createElement("td");
            td.style.textAlign = (block.aligns && block.aligns[ci]) || "left";
            const cell = document.createElement("div");
            cell.className = "zw-table-cell";
            cell.contentEditable = editable ? "true" : "false";
            cell.setAttribute("data-row", String(ri));
            cell.setAttribute("data-col", String(ci));
            cell.innerHTML = renderInlineMarkdownToHtml(row[ci] || "");
            td.appendChild(cell);
            tr.appendChild(td);
          }
          tbody.appendChild(tr);
        });
        tbl.appendChild(tbody);
        tw.appendChild(tbl);
        wrap.appendChild(tw);
        break;
      }
      case "code": {
        const card = document.createElement("div");
        card.className = "zw-code-card";
        card.setAttribute("data-wrap", block.wrap ? "true" : "false");
        card.setAttribute("data-folded", block.folded ? "true" : "false");

        const header = document.createElement("div");
        header.className = "zw-code-header";

        const langInput = document.createElement("input");
        langInput.type = "text";
        langInput.className = "zw-code-lang";
        langInput.value = block.lang || "";
        langInput.placeholder = "plain text";
        langInput.disabled = !editable;
        langInput.addEventListener("input", () => {
          pushHistorySnapshot(false);
          block.lang = langInput.value.trim();
          markBlockDirty(block);
        });
        header.appendChild(langInput);

        const tools = document.createElement("div");
        tools.className = "zw-code-tools";

        const wrapBtn = document.createElement("button");
        wrapBtn.type = "button";
        wrapBtn.className = "zw-mini-btn";
        wrapBtn.textContent = "换行";
        wrapBtn.setAttribute("data-active", block.wrap ? "true" : "false");
        wrapBtn.addEventListener("click", () => {
          block.wrap = !block.wrap;
          card.setAttribute("data-wrap", block.wrap ? "true" : "false");
          wrapBtn.setAttribute("data-active", block.wrap ? "true" : "false");
          notifyActiveCodeState(block);
        });

        const foldBtn = document.createElement("button");
        foldBtn.type = "button";
        foldBtn.className = "zw-mini-btn";
        foldBtn.textContent = block.folded ? "展开" : "折叠";
        foldBtn.setAttribute("data-active", block.folded ? "true" : "false");
        foldBtn.addEventListener("click", () => {
          block.folded = !block.folded;
          card.setAttribute("data-folded", block.folded ? "true" : "false");
          foldBtn.textContent = block.folded ? "展开" : "折叠";
          foldBtn.setAttribute("data-active", block.folded ? "true" : "false");
          notifyActiveCodeState(block);
        });

        const copyBtn = document.createElement("button");
        copyBtn.type = "button";
        copyBtn.className = "zw-mini-btn";
        copyBtn.textContent = "复制";
        copyBtn.addEventListener("click", () => {
          copyTextFallback(block.code || "");
          copyBtn.textContent = "已复制";
          setTimeout(() => { copyBtn.textContent = "复制"; }, 1200);
        });

        tools.appendChild(wrapBtn);
        tools.appendChild(foldBtn);
        tools.appendChild(copyBtn);
        header.appendChild(tools);
        card.appendChild(header);

        const editorWrap = document.createElement("div");
        editorWrap.className = "zw-code-editor-wrap";
        const pre = document.createElement("pre");
        pre.className = "zw-code-pre";
        pre.contentEditable = editable ? "true" : "false";
        pre.spellcheck = false;
        pre.innerHTML = highlightCodeHtml(block.code || "");

        pre.addEventListener("focus", () => {
          state.activeBlockId = block.id;
          notifyActiveCodeState(block);
        });
        pre.addEventListener("blur", () => {
          pre.innerHTML = highlightCodeHtml(block.code || "");
        });
        pre.addEventListener("input", () => {
          if (state.composing) return;
          pushHistorySnapshot(false);
          block.code = (pre.innerText || "").replace(/\r\n/g, "\n").replace(/\n$/, "");
          markBlockDirty(block);
        });
        pre.addEventListener("keydown", (ev) => {
          if (ev.key === "Tab") {
            ev.preventDefault();
            document.execCommand("insertText", false, "  ");
          } else if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "a") {
            ev.preventDefault();
            const r = document.createRange();
            r.selectNodeContents(pre);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(r);
          } else if (ev.key === "Enter" && (ev.metaKey || ev.ctrlKey)) {
            ev.preventDefault();
            insertBlockAfter(block.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true });
          }
        });

        editorWrap.appendChild(pre);
        card.appendChild(editorWrap);
        wrap.appendChild(card);
        break;
      }
      case "math": {
        const mb = document.createElement("div");
        mb.className = "zw-math-block";
        mb.setAttribute("data-tex", block.tex || "");
        mb.title = editable ? "点击编辑 LaTeX 数学公式" : "";
        mb.innerHTML = texToMathML(block.tex || "", true);
        mb.addEventListener("click", (ev) => {
          if (!isEditableNow()) return;
          ev.stopPropagation();
          openMathPopover({
            initialTex: block.tex || "",
            displayMode: true,
            anchorRect: mb.getBoundingClientRect(),
            onCommit: (nextTex) => {
              pushHistorySnapshot(true);
              block.tex = nextTex;
              mb.setAttribute("data-tex", nextTex);
              mb.innerHTML = texToMathML(nextTex, true);
              markBlockDirty(block);
            }
          });
        });
        wrap.appendChild(mb);
        break;
      }
      case "mermaid": {
        const mc = document.createElement("div");
        mc.className = "zw-mermaid-card";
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
        stage.innerHTML = renderMermaidSvg(block.code || "");

        const srcArea = document.createElement("textarea");
        srcArea.className = "zw-mermaid-source";
        srcArea.value = block.code || "";
        srcArea.disabled = !editable;
        srcArea.hidden = (block.viewMode || "preview") === "preview";

        const updateModeLabel = () => {
          const vm = block.viewMode || "preview";
          modeBtn.textContent = vm === "preview" ? "编辑源码" : "隐藏源码";
          srcArea.hidden = vm === "preview";
        };
        updateModeLabel();

        modeBtn.addEventListener("click", () => {
          if (!editable && (block.viewMode || "preview") === "preview") return;
          block.viewMode = (block.viewMode || "preview") === "preview" ? "split" : "preview";
          updateModeLabel();
          if (!srcArea.hidden) srcArea.focus();
        });

        srcArea.addEventListener("input", () => {
          pushHistorySnapshot(false);
          block.code = srcArea.value;
          stage.innerHTML = renderMermaidSvg(block.code);
          markBlockDirty(block);
        });

        if (editable) tools.appendChild(modeBtn);
        header.appendChild(tools);
        mc.appendChild(header);
        mc.appendChild(stage);
        mc.appendChild(srcArea);
        wrap.appendChild(mc);
        break;
      }
      case "image": {
        const ic = document.createElement("div");
        ic.className = "zw-image-card";
        const frame = document.createElement("div");
        frame.className = "zw-image-frame";
        const img = document.createElement("img");
        img.src = resolveImageUrl(block.src);
        img.alt = block.alt || "";
        img.addEventListener("click", () => {
          openLightbox(img.src, block.alt || block.src || "");
          if (isAssetRelativePath(block.src)) {
            postHost({ type: "preview_image", relative_path: block.src, alt: block.alt || "" });
          }
        });
        frame.appendChild(img);
        ic.appendChild(frame);

        const cap = document.createElement("div");
        cap.className = "zw-image-caption";
        cap.contentEditable = editable ? "true" : "false";
        cap.textContent = block.alt || "";
        cap.addEventListener("input", () => {
          if (state.composing) return;
          pushHistorySnapshot(false);
          block.alt = (cap.textContent || "").replace(/\r?\n/g, " ").trim();
          img.alt = block.alt;
          markBlockDirty(block);
        });
        ic.appendChild(cap);
        wrap.appendChild(ic);
        break;
      }
    }
    return wrap;
  }

  function renderAllRichBlocks() {
    computeHeadingNumbers();
    const frag = document.createDocumentFragment();
    for (const block of state.blocks) {
      frag.appendChild(buildBlockElement(block));
    }
    dom.richRoot.innerHTML = "";
    dom.richRoot.appendChild(frag);
    hideFloatingOverlays();
  }

  function rerenderBlock(blockId) {
    const idx = state.blocks.findIndex((b) => b.id === blockId);
    if (idx === -1) return null;
    computeHeadingNumbers();
    const nextEl = buildBlockElement(state.blocks[idx]);
    const oldEl = dom.richRoot.querySelector('[data-block-id="' + blockId + '"]');
    if (oldEl && oldEl.parentNode) {
      oldEl.parentNode.replaceChild(nextEl, oldEl);
    } else {
      dom.richRoot.appendChild(nextEl);
    }
    return nextEl;
  }

  function findBlockById(blockId) {
    return state.blocks.find((b) => b.id === blockId) || null;
  }

  function insertBlockAfter(anchorBlockId, newBlock, focusNew = true) {
    const idx = state.blocks.findIndex((b) => b.id === anchorBlockId);
    const insertIdx = idx === -1 ? state.blocks.length : idx + 1;
    state.blocks.splice(insertIdx, 0, newBlock);
    computeHeadingNumbers();
    const el = buildBlockElement(newBlock);
    const anchorEl = dom.richRoot.querySelector('[data-block-id="' + anchorBlockId + '"]');
    if (anchorEl && anchorEl.nextSibling) {
      dom.richRoot.insertBefore(el, anchorEl.nextSibling);
    } else {
      dom.richRoot.appendChild(el);
    }
    markDocumentDirty();
    if (focusNew) focusBlock(newBlock.id, false);
    return newBlock;
  }

  function removeBlockById(blockId, focusAdjacent = true) {
    const idx = state.blocks.findIndex((b) => b.id === blockId);
    if (idx === -1) return;
    if (state.blocks.length === 1) {
      state.blocks[0] = { id: newBlockId(), type: "paragraph", text: "", dirty: true };
      renderAllRichBlocks();
      markDocumentDirty();
      if (focusAdjacent) focusBlock(state.blocks[0].id, false);
      return;
    }
    const prevId = idx > 0 ? state.blocks[idx - 1].id : state.blocks[idx + 1].id;
    state.blocks.splice(idx, 1);
    const el = dom.richRoot.querySelector('[data-block-id="' + blockId + '"]');
    if (el && el.parentNode) el.parentNode.removeChild(el);
    markDocumentDirty();
    if (focusAdjacent && prevId) focusBlock(prevId, idx > 0);
  }

  function focusBlock(blockId, atEnd = false, listItemIdx = 0) {
    const blockEl = dom.richRoot.querySelector('[data-block-id="' + blockId + '"]');
    if (!blockEl) return;
    state.activeBlockId = blockId;
    const block = findBlockById(blockId);
    if (!block) return;

    if (block.type === "mermaid" && block.viewMode !== "preview") {
      const ta = blockEl.querySelector(".zw-mermaid-source");
      if (ta) { ta.focus(); return; }
    }
    if (block.type === "code") {
      const pre = blockEl.querySelector(".zw-code-pre");
      if (pre) { placeCaret(pre, atEnd); return; }
    }
    if (block.type === "list") {
      const itemEl = blockEl.querySelector('.zw-list-body[data-item-idx="' + listItemIdx + '"]') ||
        blockEl.querySelector(".zw-list-body");
      if (itemEl) { placeCaret(itemEl, atEnd); return; }
    }
    if (block.type === "table") {
      const cell = blockEl.querySelector(".zw-table-cell");
      if (cell) { placeCaret(cell, atEnd); return; }
    }
    const editable = blockEl.querySelector(".zw-editable");
    if (editable) placeCaret(editable, atEnd);
  }

  function placeCaret(el, atEnd) {
    el.focus();
    const sel = window.getSelection();
    if (!sel) return;
    const range = document.createRange();
    range.selectNodeContents(el);
    range.collapse(!atEnd);
    sel.removeAllRanges();
    sel.addRange(range);
  }

  function placeCaretAtTextOffset(el, charOffset) {
    el.focus();
    const sel = window.getSelection();
    if (!sel) return;
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let rem = charOffset;
    let node = walker.nextNode();
    while (node) {
      const len = node.nodeValue.length;
      if (rem <= len) {
        const r = document.createRange();
        r.setStart(node, rem);
        r.collapse(true);
        sel.removeAllRanges();
        sel.addRange(r);
        return;
      }
      rem -= len;
      node = walker.nextNode();
    }
    placeCaret(el, true);
  }

  // =========================================================================
  // Shadow-Draft Sync & Undo/Redo History
  // =========================================================================
  function markBlockDirty(block) {
    block.dirty = true;
    markDocumentDirty();
  }

  function markDocumentDirty() {
    state.hasUserMutation = true;
    state.editSeq += 1;
    refreshHeadingNumbersAndOutline();
    scheduleShadowSync();
  }

  function scheduleShadowSync() {
    if (state.composing) {
      state.pendingFlush = true;
      return;
    }
    if (state.syncTimer) clearTimeout(state.syncTimer);
    const approxLen = state.mode === "source" ? dom.sourceArea.value.length : state.originalMarkdown.length;
    const delay = approxLen > 200000 ? 350 : SHADOW_SYNC_MS;
    state.syncTimer = setTimeout(() => {
      state.syncTimer = null;
      flushShadowDraftNow();
    }, delay);
  }

  function flushShadowDraftNow() {
    if (state.syncTimer) {
      clearTimeout(state.syncTimer);
      state.syncTimer = null;
    }
    if (!state.hasUserMutation) return;
    if (state.composing) {
      state.pendingFlush = true;
      return;
    }
    state.pendingFlush = false;
    const md = serializeDocument();
    saveLruState(md);
    postHost({
      type: "doc_mutated",
      doc_session_id: state.docSessionId,
      markdown: md,
      edit_seq: state.editSeq
    });
  }

  function pushHistorySnapshot(forceNewGroup) {
    if (state.composing) return;
    const now = performance.now();
    const md = serializeDocument();
    if (state.historyIndex >= 0 && state.history[state.historyIndex] && state.history[state.historyIndex].markdown === md) {
      return;
    }
    if (state.historyIndex < state.history.length - 1) {
      state.history = state.history.slice(0, state.historyIndex + 1);
    }
    const coalesce = !forceNewGroup && state.historyIndex > 0 && (now - state.lastHistoryTime) < UNDO_COALESCE_MS;
    if (coalesce) {
      state.lastHistoryTime = now;
      return;
    }
    state.history.push({
      markdown: md,
      activeBlockIdx: state.blocks.findIndex((b) => b.id === state.activeBlockId),
      scrollTop: dom.scroll.scrollTop
    });
    if (state.history.length > MAX_HISTORY) {
      state.history.shift();
    }
    state.historyIndex = state.history.length - 1;
    state.lastHistoryTime = now;
  }

  function commitCurrentHistoryTail() {
    const md = serializeDocument();
    if (state.historyIndex >= 0 && state.history[state.historyIndex] && state.history[state.historyIndex].markdown === md) {
      return;
    }
    if (state.historyIndex < state.history.length - 1) {
      state.history = state.history.slice(0, state.historyIndex + 1);
    }
    state.history.push({
      markdown: md,
      activeBlockIdx: state.blocks.findIndex((b) => b.id === state.activeBlockId),
      scrollTop: dom.scroll.scrollTop
    });
    state.historyIndex = state.history.length - 1;
  }

  function performUndoRedo(isRedo) {
    if (state.readOnly) return;
    commitCurrentHistoryTail();
    const targetIdx = isRedo ? state.historyIndex + 1 : state.historyIndex - 1;
    if (targetIdx < 0 || targetIdx >= state.history.length) return;
    state.historyIndex = targetIdx;
    const snap = state.history[targetIdx];
    applyMarkdownSnapshotFromHistory(snap.markdown, snap.activeBlockIdx, snap.scrollTop);
  }

  function applyMarkdownSnapshotFromHistory(md, activeBlockIdx, scrollTop) {
    state.hasUserMutation = (md !== state.originalMarkdown);
    state.editSeq += 1;
    if (state.mode === "source") {
      dom.sourceArea.value = md;
    } else {
      state.blocks = parseMarkdownToBlocks(md);
      renderAllRichBlocks();
      if (activeBlockIdx >= 0 && activeBlockIdx < state.blocks.length) {
        focusBlock(state.blocks[activeBlockIdx].id, true);
      }
    }
    dom.scroll.scrollTop = scrollTop || 0;
    refreshHeadingNumbersAndOutline();
    if (state.hasUserMutation) {
      flushShadowDraftNow();
    } else {
      postHost({
        type: "doc_mutated",
        doc_session_id: state.docSessionId,
        markdown: md,
        edit_seq: state.editSeq
      });
    }
  }

  function saveLruState(currentMd) {
    if (!state.noteKey) return;
    if (state.noteCache.has(state.noteKey)) {
      state.noteCache.delete(state.noteKey);
    }
    state.noteCache.set(state.noteKey, {
      markdown: currentMd,
      scrollTop: dom.scroll.scrollTop,
      history: state.history.slice(-40),
      historyIndex: Math.min(state.historyIndex, 39)
    });
    while (state.noteCache.size > MAX_LRU_NOTES) {
      const oldest = state.noteCache.keys().next().value;
      state.noteCache.delete(oldest);
    }
  }

  // =========================================================================
  // Rich Editing Input Rules, Keyboard Navigation & Inline Formatting
  // =========================================================================
  function getEditableContext(target) {
    if (!target || !target.closest) return null;
    const blockEl = target.closest(".zw-block");
    if (!blockEl) return null;
    const block = findBlockById(blockEl.getAttribute("data-block-id"));
    if (!block) return null;
    const tableCell = target.closest(".zw-table-cell");
    const listBody = target.closest(".zw-list-body");
    const editable = target.closest(".zw-editable");
    return { blockEl, block, tableCell, listBody, editable };
  }

  function isSelectionAtStart(container) {
    const sel = window.getSelection();
    if (!sel || !sel.isCollapsed || sel.rangeCount === 0) return false;
    const r = sel.getRangeAt(0).cloneRange();
    r.selectNodeContents(container);
    r.setEnd(sel.anchorNode, sel.anchorOffset);
    return r.toString().length === 0;
  }

  function isSelectionAtEnd(container) {
    const sel = window.getSelection();
    if (!sel || !sel.isCollapsed || sel.rangeCount === 0) return false;
    const r = sel.getRangeAt(0).cloneRange();
    r.selectNodeContents(container);
    r.setStart(sel.focusNode, sel.focusOffset);
    return r.toString().replace(/\n$/, "").length === 0;
  }

  function splitEditableAtCaret(container) {
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) return { before: domNodeToInlineMarkdown(container), after: "" };
    const range = sel.getRangeAt(0);
    if (!range.collapsed) range.deleteContents();

    const preRange = document.createRange();
    preRange.selectNodeContents(container);
    preRange.setEnd(range.startContainer, range.startOffset);
    const preFrag = preRange.cloneContents();
    const preDiv = document.createElement("div");
    preDiv.appendChild(preFrag);

    const postRange = document.createRange();
    postRange.selectNodeContents(container);
    postRange.setStart(range.endContainer, range.endOffset);
    const postFrag = postRange.cloneContents();
    const postDiv = document.createElement("div");
    postDiv.appendChild(postFrag);

    return {
      before: domNodeToInlineMarkdown(preDiv),
      after: domNodeToInlineMarkdown(postDiv)
    };
  }

  function tryBlockInputRule(block, editableEl) {
    if (block.type !== "paragraph") return false;
    const rawText = domNodeToInlineMarkdown(editableEl);
    if (rawText.indexOf("\n") !== -1) return false;

    const hm = rawText.match(/^(#{1,6})\s(.*)$/);
    if (hm) {
      pushHistorySnapshot(true);
      block.type = "heading";
      block.level = hm[1].length;
      block.text = hm[2];
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true);
      markDocumentDirty();
      return true;
    }

    const tm = rawText.match(/^(?:[-*+]\s+)?\[([ xX])\]\s(.*)$/);
    if (tm) {
      pushHistorySnapshot(true);
      block.type = "list";
      block.listKind = "task";
      block.items = [{ kind: "task", indent: 0, checked: tm[1].toLowerCase() === "x", text: tm[2], marker: "-" }];
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true, 0);
      markDocumentDirty();
      return true;
    }

    const bm = rawText.match(/^([-*+])\s(.*)$/);
    if (bm) {
      pushHistorySnapshot(true);
      block.type = "list";
      block.listKind = "bullet";
      block.items = [{ kind: "bullet", indent: 0, checked: false, text: bm[2], marker: bm[1] }];
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true, 0);
      markDocumentDirty();
      return true;
    }

    const om = rawText.match(/^(\d+)\.\s(.*)$/);
    if (om) {
      pushHistorySnapshot(true);
      block.type = "list";
      block.listKind = "ordered";
      block.items = [{ kind: "ordered", indent: 0, checked: false, text: om[2], marker: "1." }];
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true, 0);
      markDocumentDirty();
      return true;
    }

    const qm = rawText.match(/^>\s(.*)$/);
    if (qm) {
      pushHistorySnapshot(true);
      block.type = "quote";
      block.text = qm[1];
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true);
      markDocumentDirty();
      return true;
    }

    return false;
  }

  function tryInlineAutoFormat(block, containerEl, listItemIdx) {
    const md = domNodeToInlineMarkdown(containerEl);
    const hasUnrenderedSyntax =
      /\*\*[^*\n]+\*\*/.test(md) ||
      /~~[^~\n]+~~/.test(md) ||
      /`[^`\n]+`/.test(md) ||
      /\$[^$\n]+\$/.test(md) ||
      /\[[^\]]+\]\([^)\s]+\)/.test(md);
    if (!hasUnrenderedSyntax) return false;

    const sel = window.getSelection();
    let caretChars = md.length;
    if (sel && sel.rangeCount > 0) {
      const r = document.createRange();
      r.selectNodeContents(containerEl);
      r.setEnd(sel.focusNode, sel.focusOffset);
      caretChars = r.toString().length;
    }

    containerEl.innerHTML = renderInlineMarkdownToHtml(md);
    if (block.type === "list" && typeof listItemIdx === "number" && block.items[listItemIdx]) {
      block.items[listItemIdx].text = md;
    } else {
      block.text = md;
    }
    placeCaretAtTextOffset(containerEl, Math.min(caretChars, (containerEl.textContent || "").length));
    return true;
  }

  // =========================================================================
  // Slash Command Menu
  // =========================================================================
  function updateSlashMenuState(block, editableEl) {
    if (!isEditableNow() || block.type !== "paragraph") {
      closeSlashMenu();
      return;
    }
    const text = (editableEl.textContent || "").trim();
    if (!text.startsWith("/") || text.length > 24 || text.indexOf(" ") !== -1) {
      closeSlashMenu();
      return;
    }
    const filter = text.slice(1).toLowerCase();
    const filtered = SLASH_ITEMS.filter((it) =>
      !filter || it.id.indexOf(filter) !== -1 || it.label.toLowerCase().indexOf(filter) !== -1
    );
    if (filtered.length === 0) {
      closeSlashMenu();
      return;
    }
    state.slash.open = true;
    state.slash.blockId = block.id;
    state.slash.filter = filter;
    state.slash.selectedIndex = Math.min(state.slash.selectedIndex, filtered.length - 1);
    renderSlashMenu(filtered, editableEl);
  }

  function renderSlashMenu(items, anchorEl) {
    dom.slashMenu.innerHTML = "";
    items.forEach((item, idx) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "zw-slash-item";
      btn.setAttribute("data-selected", idx === state.slash.selectedIndex ? "true" : "false");
      btn.innerHTML = "<span>" + escapeHtml(item.label) + '</span><span class="zw-slash-hint">' + escapeHtml(item.hint) + "</span>";
      btn.addEventListener("mousedown", (ev) => {
        ev.preventDefault();
        executeSlashItem(item);
      });
      dom.slashMenu.appendChild(btn);
    });
    const rect = anchorEl.getBoundingClientRect();
    const left = Math.min(window.innerWidth - 236, Math.max(12, rect.left));
    let top = rect.bottom + 6;
    if (top + 260 > window.innerHeight) top = Math.max(12, rect.top - 260);
    dom.slashMenu.style.left = left + "px";
    dom.slashMenu.style.top = top + "px";
    dom.slashMenu.hidden = false;
  }

  function closeSlashMenu() {
    state.slash.open = false;
    state.slash.blockId = null;
    state.slash.filter = "";
    state.slash.selectedIndex = 0;
    dom.slashMenu.hidden = true;
  }

  function executeSlashItem(item) {
    const blockId = state.slash.blockId;
    closeSlashMenu();
    const block = findBlockById(blockId);
    if (!block) return;
    pushHistorySnapshot(true);
    block.text = "";
    block.dirty = true;
    rerenderBlock(block.id);
    state.activeBlockId = block.id;
    if (item.cmd === "pick_image") {
      markDocumentDirty();
      postHost({ type: "request_insert_image", doc_session_id: state.docSessionId });
      return;
    }
    execEditorCommand(item.cmd);
  }

  // =========================================================================
  // Floating Selection Bubble & Table Control Bar
  // =========================================================================
  function hideFloatingOverlays() {
    dom.bubbleBar.hidden = true;
    dom.tableBar.hidden = true;
    closeSlashMenu();
    closePopover();
  }

  function updateFloatingBars() {
    if (!isEditableNow()) {
      dom.bubbleBar.hidden = true;
      dom.tableBar.hidden = true;
      return;
    }
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) {
      dom.bubbleBar.hidden = true;
      return;
    }
    const anchorEl = sel.anchorNode && (sel.anchorNode.nodeType === Node.ELEMENT_NODE ? sel.anchorNode : sel.anchorNode.parentElement);
    if (!anchorEl || !dom.richRoot.contains(anchorEl)) {
      dom.bubbleBar.hidden = true;
      dom.tableBar.hidden = true;
      return;
    }

    // Table bar check
    const cell = anchorEl.closest(".zw-table-cell");
    if (cell) {
      const blockEl = cell.closest(".zw-block");
      const tableWrap = cell.closest(".zw-table-wrap");
      if (blockEl && tableWrap) {
        state.activeBlockId = blockEl.getAttribute("data-block-id");
        state.activeTablePos = {
          blockId: state.activeBlockId,
          row: parseInt(cell.getAttribute("data-row") || "-1", 10),
          col: parseInt(cell.getAttribute("data-col") || "0", 10)
        };
        const tr = tableWrap.getBoundingClientRect();
        const top = Math.max(6, tr.top - 36);
        const left = Math.min(window.innerWidth - 360, Math.max(8, tr.left));
        dom.tableBar.style.top = top + "px";
        dom.tableBar.style.left = left + "px";
        dom.tableBar.hidden = false;
      }
    } else {
      dom.tableBar.hidden = true;
      state.activeTablePos = null;
    }

    // Selection bubble bar check
    if (sel.isCollapsed || anchorEl.closest(".zw-code-pre")) {
      dom.bubbleBar.hidden = true;
      return;
    }
    const range = sel.getRangeAt(0);
    const rect = range.getBoundingClientRect();
    if (!rect || (rect.width === 0 && rect.height === 0)) {
      dom.bubbleBar.hidden = true;
      return;
    }
    state.savedRange = range.cloneRange();
    const top = Math.max(6, rect.top - 40);
    const left = Math.min(window.innerWidth - 300, Math.max(8, rect.left + rect.width / 2 - 140));
    dom.bubbleBar.style.top = top + "px";
    dom.bubbleBar.style.left = left + "px";
    dom.bubbleBar.hidden = false;
  }

  function applyTableCommand(tcmd) {
    const pos = state.activeTablePos;
    if (!pos) return;
    const block = findBlockById(pos.blockId);
    if (!block || block.type !== "table") return;
    pushHistorySnapshot(true);
    const cols = block.headers.length;
    let nextRow = pos.row;
    let nextCol = pos.col;

    if (tcmd === "row_above") {
      const empty = Array(cols).fill("");
      const insertAt = Math.max(0, pos.row);
      block.rows.splice(insertAt, 0, empty);
      nextRow = insertAt;
    } else if (tcmd === "row_below") {
      const empty = Array(cols).fill("");
      const insertAt = pos.row < 0 ? 0 : pos.row + 1;
      block.rows.splice(insertAt, 0, empty);
      nextRow = insertAt;
    } else if (tcmd === "row_del") {
      if (pos.row >= 0 && block.rows.length > 1) {
        block.rows.splice(pos.row, 1);
        nextRow = Math.min(pos.row, block.rows.length - 1);
      } else if (pos.row >= 0 && block.rows.length === 1) {
        block.rows[0] = Array(cols).fill("");
      }
    } else if (tcmd === "col_left" || tcmd === "col_right") {
      const insertAt = tcmd === "col_left" ? pos.col : pos.col + 1;
      block.headers.splice(insertAt, 0, "列 " + (cols + 1));
      block.aligns.splice(insertAt, 0, "left");
      for (const r of block.rows) r.splice(insertAt, 0, "");
      nextCol = insertAt;
    } else if (tcmd === "col_del") {
      if (cols > 1) {
        block.headers.splice(pos.col, 1);
        block.aligns.splice(pos.col, 1);
        for (const r of block.rows) r.splice(pos.col, 1);
        nextCol = Math.min(pos.col, block.headers.length - 1);
      }
    } else if (tcmd === "align_left" || tcmd === "align_center" || tcmd === "align_right") {
      block.aligns[pos.col] = tcmd.replace("align_", "");
    }

    block.dirty = true;
    const blockEl = rerenderBlock(block.id);
    markDocumentDirty();
    if (blockEl) {
      const targetCell = blockEl.querySelector('.zw-table-cell[data-row="' + nextRow + '"][data-col="' + nextCol + '"]');
      if (targetCell) placeCaret(targetCell, true);
    }
  }

  // =========================================================================
  // Math & Link Popovers + Image Lightbox
  // =========================================================================
  function openPopoverAt(title, anchorRect, buildBody, onApply) {
    dom.popoverTitle.textContent = title;
    dom.popoverBody.innerHTML = "";
    buildBody(dom.popoverBody);
    state.popoverAction = onApply;
    const left = anchorRect
      ? Math.min(window.innerWidth - 356, Math.max(12, anchorRect.left))
      : Math.max(12, (window.innerWidth - 340) / 2);
    let top = anchorRect ? anchorRect.bottom + 8 : 80;
    if (top + 210 > window.innerHeight) {
      top = Math.max(12, (anchorRect ? anchorRect.top : 220) - 210);
    }
    dom.popover.style.left = left + "px";
    dom.popover.style.top = top + "px";
    dom.popover.hidden = false;
  }

  function closePopover() {
    dom.popover.hidden = true;
    state.popoverAction = null;
  }

  function openMathPopover(opts) {
    let inputEl;
    openPopoverAt(opts.displayMode ? "编辑数学公式块 (LaTeX)" : "编辑行内公式 (LaTeX)", opts.anchorRect, (body) => {
      inputEl = document.createElement("textarea");
      inputEl.className = "zw-field-input";
      inputEl.rows = opts.displayMode ? 3 : 2;
      inputEl.placeholder = "例如: \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}";
      inputEl.value = opts.initialTex || "";

      const preview = document.createElement("div");
      preview.className = "zw-math-preview";
      preview.innerHTML = texToMathML(inputEl.value, opts.displayMode);

      inputEl.addEventListener("input", () => {
        preview.innerHTML = texToMathML(inputEl.value, opts.displayMode);
      });
      inputEl.addEventListener("keydown", (ev) => {
        if (ev.key === "Enter" && (!opts.displayMode || ev.metaKey || ev.ctrlKey)) {
          ev.preventDefault();
          if (state.popoverAction) state.popoverAction();
        } else if (ev.key === "Escape") {
          ev.preventDefault();
          closePopover();
        }
      });

      body.appendChild(inputEl);
      body.appendChild(preview);
      setTimeout(() => inputEl.focus(), 10);
    }, () => {
      const val = (inputEl.value || "").trim();
      closePopover();
      if (opts.onCommit) opts.onCommit(val);
    });
  }

  function openLinkPopover(initialText, initialUrl, anchorRect, onCommit) {
    let textInput;
    let urlInput;
    openPopoverAt("插入 / 编辑链接", anchorRect, (body) => {
      textInput = document.createElement("input");
      textInput.type = "text";
      textInput.className = "zw-field-input";
      textInput.placeholder = "显示文本";
      textInput.value = initialText || "";

      urlInput = document.createElement("input");
      urlInput.type = "url";
      urlInput.className = "zw-field-input";
      urlInput.placeholder = "https://example.com";
      urlInput.value = initialUrl || "https://";

      const onKey = (ev) => {
        if (ev.key === "Enter") {
          ev.preventDefault();
          if (state.popoverAction) state.popoverAction();
        } else if (ev.key === "Escape") {
          ev.preventDefault();
          closePopover();
        }
      };
      textInput.addEventListener("keydown", onKey);
      urlInput.addEventListener("keydown", onKey);

      body.appendChild(textInput);
      body.appendChild(urlInput);
      setTimeout(() => {
        urlInput.focus();
        urlInput.select();
      }, 10);
    }, () => {
      const url = (urlInput.value || "").trim();
      const label = (textInput.value || "").trim() || url;
      closePopover();
      if (url && onCommit) onCommit(label, url);
    });
  }

  function openLightbox(src, caption) {
    dom.lightboxImg.src = src;
    dom.lightboxCaption.textContent = caption || "";
    dom.lightbox.hidden = false;
  }

  function closeLightbox() {
    dom.lightbox.hidden = true;
    dom.lightboxImg.removeAttribute("src");
  }

  // =========================================================================
  // Commands Execution (Toolbar, Shortcuts, Bubble Bar & Slash Menu)
  // =========================================================================
  function wrapSourceSelection(prefix, suffix, placeholder) {
    const ta = dom.sourceArea;
    const start = ta.selectionStart || 0;
    const end = ta.selectionEnd || 0;
    const val = ta.value;
    const sel = val.slice(start, end) || placeholder || "";
    pushHistorySnapshot(true);
    ta.setRangeText(prefix + sel + suffix, start, end, "select");
    ta.focus();
    ta.setSelectionRange(start + prefix.length, start + prefix.length + sel.length);
    markDocumentDirty();
  }

  function insertSourceBlock(snippet) {
    const ta = dom.sourceArea;
    const pos = ta.selectionStart || 0;
    const val = ta.value;
    const needLead = pos > 0 && val[pos - 1] !== "\n" ? "\n\n" : (pos > 0 && val[pos - 2] !== "\n" ? "\n" : "");
    pushHistorySnapshot(true);
    ta.setRangeText(needLead + snippet + "\n", pos, ta.selectionEnd || pos, "end");
    ta.focus();
    markDocumentDirty();
  }

  function syncBlockModelFromDom(blockId) {
    const block = findBlockById(blockId);
    const blockEl = dom.richRoot.querySelector('[data-block-id="' + blockId + '"]');
    if (!block || !blockEl) return;
    if (block.type === "heading" || block.type === "paragraph" || block.type === "quote") {
      const ed = blockEl.querySelector(".zw-editable");
      if (ed) block.text = domNodeToInlineMarkdown(ed);
    } else if (block.type === "list") {
      const bodies = blockEl.querySelectorAll(".zw-list-body");
      bodies.forEach((bEl) => {
        const idx = parseInt(bEl.getAttribute("data-item-idx") || "0", 10);
        if (block.items[idx]) block.items[idx].text = domNodeToInlineMarkdown(bEl);
      });
    } else if (block.type === "table") {
      const cells = blockEl.querySelectorAll(".zw-table-cell");
      cells.forEach((cEl) => {
        const r = parseInt(cEl.getAttribute("data-row") || "-1", 10);
        const c = parseInt(cEl.getAttribute("data-col") || "0", 10);
        const val = domNodeToInlineMarkdown(cEl);
        if (r === -1 && c < block.headers.length) block.headers[c] = val;
        else if (r >= 0 && block.rows[r] && c < block.headers.length) block.rows[r][c] = val;
      });
    }
  }

  function applyRichInlineCommand(kind) {
    const sel = window.getSelection();
    if ((!sel || sel.rangeCount === 0 || !dom.richRoot.contains(sel.anchorNode)) && state.savedRange) {
      sel.removeAllRanges();
      sel.addRange(state.savedRange);
    }
    if (!sel || sel.rangeCount === 0) return;
    const anchorEl = sel.anchorNode.nodeType === Node.ELEMENT_NODE ? sel.anchorNode : sel.anchorNode.parentElement;
    const ctx = getEditableContext(anchorEl);
    if (!ctx || (!ctx.editable && !ctx.tableCell)) return;

    const container = ctx.tableCell || ctx.editable;
    pushHistorySnapshot(true);

    if (kind === "bold") {
      document.execCommand("bold", false, null);
    } else if (kind === "italic") {
      document.execCommand("italic", false, null);
    } else if (kind === "strike") {
      document.execCommand("strikeThrough", false, null);
    } else if (kind === "inline_code") {
      const range = sel.getRangeAt(0);
      const existingCode = anchorEl.closest("code.zw-inline-code");
      if (existingCode) {
        const txt = document.createTextNode(existingCode.textContent || "");
        existingCode.parentNode.replaceChild(txt, existingCode);
      } else {
        const selected = range.toString() || "code";
        const codeEl = document.createElement("code");
        codeEl.className = "zw-inline-code";
        codeEl.textContent = selected;
        range.deleteContents();
        range.insertNode(codeEl);
        const after = document.createRange();
        after.setStartAfter(codeEl);
        after.collapse(true);
        sel.removeAllRanges();
        sel.addRange(after);
      }
    } else if (kind === "inline_math") {
      const range = sel.getRangeAt(0).cloneRange();
      const rect = range.getBoundingClientRect();
      const initial = range.toString().trim() || "x^2 + y^2 = z^2";
      openMathPopover({
        initialTex: initial,
        displayMode: false,
        anchorRect: rect,
        onCommit: (nextTex) => {
          if (!nextTex) return;
          const span = document.createElement("span");
          span.className = "zw-math-inline";
          span.contentEditable = "false";
          span.setAttribute("data-tex", nextTex);
          span.innerHTML = texToMathML(nextTex, false);
          range.deleteContents();
          range.insertNode(span);
          const space = document.createTextNode(" ");
          span.after(space);
          syncBlockModelFromDom(ctx.block.id);
          markBlockDirty(ctx.block);
        }
      });
      return;
    } else if (kind === "link") {
      const range = sel.getRangeAt(0).cloneRange();
      const rect = range.getBoundingClientRect();
      const existingLink = anchorEl.closest("a.zw-link");
      const initText = existingLink ? existingLink.textContent : range.toString();
      const initUrl = existingLink ? (existingLink.getAttribute("data-href") || existingLink.getAttribute("href")) : "https://";
      openLinkPopover(initText, initUrl, rect, (label, url) => {
        if (existingLink) {
          existingLink.textContent = label;
          existingLink.href = url;
          existingLink.setAttribute("data-href", url);
        } else {
          const a = document.createElement("a");
          a.className = "zw-link";
          a.href = url;
          a.setAttribute("data-href", url);
          a.textContent = label;
          range.deleteContents();
          range.insertNode(a);
        }
        syncBlockModelFromDom(ctx.block.id);
        markBlockDirty(ctx.block);
      });
      return;
    }

    // Normalize WebKit <b>/<i>/<strike> into clean semantic tags via AST round-trip on block model
    syncBlockModelFromDom(ctx.block.id);
    markBlockDirty(ctx.block);
    container.focus();
  }

  function resolveTargetBlock() {
    if (state.activeBlockId) {
      const b = findBlockById(state.activeBlockId);
      if (b) return b;
    }
    return state.blocks[state.blocks.length - 1] || null;
  }

  function execEditorCommand(cmd, arg) {
    if (cmd === "flush_now") {
      flushShadowDraftNow();
      return;
    }
    if (state.readOnly && cmd !== "toggle_code_wrap" && cmd !== "toggle_code_fold") return;
    if (cmd === "undo") { performUndoRedo(false); return; }
    if (cmd === "redo") { performUndoRedo(true); return; }

    if (state.mode === "source") {
      switch (cmd) {
        case "bold": wrapSourceSelection("**", "**", "粗体文本"); return;
        case "italic": wrapSourceSelection("*", "*", "斜体文本"); return;
        case "strike": wrapSourceSelection("~~", "~~", "删除线"); return;
        case "inline_code": wrapSourceSelection("`", "`", "code"); return;
        case "inline_math": wrapSourceSelection("$", "$", "E=mc^2"); return;
        case "link": wrapSourceSelection("[", "](https://)", "链接文本"); return;
        case "h1": case "h2": case "h3": case "h4": case "h5": case "h6": {
          const lvl = parseInt(cmd.slice(1), 10);
          insertSourceBlock("#".repeat(lvl) + " 标题");
          return;
        }
        case "bullet_list": insertSourceBlock("- 列表项"); return;
        case "ordered_list": insertSourceBlock("1. 列表项"); return;
        case "task_list": insertSourceBlock("- [ ] 待办事项"); return;
        case "quote": insertSourceBlock("> 引用内容"); return;
        case "hr": insertSourceBlock("---"); return;
        case "code_block": insertSourceBlock("```" + (arg || "") + "\n\n```"); return;
        case "math_block": insertSourceBlock("$$\n\\sum_{i=1}^{n} x_i\n$$"); return;
        case "mermaid": insertSourceBlock("```mermaid\nflowchart LR\n  A[开始] --> B{判断}\n  B -->|通过| C[完成]\n```"); return;
        case "table": insertSourceBlock("| 列 1 | 列 2 | 列 3 |\n| :--- | :--- | :--- |\n| 内容 | 内容 | 内容 |"); return;
      }
      return;
    }

    if (cmd === "bold" || cmd === "italic" || cmd === "strike" || cmd === "inline_code" || cmd === "link" || cmd === "inline_math") {
      applyRichInlineCommand(cmd);
      return;
    }

    const block = resolveTargetBlock();
    if (!block) return;

    if (cmd === "copy_code") {
      if (block.type === "code" && navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(block.code || "").catch(() => {});
      }
      return;
    }

    if (cmd === "toggle_code_wrap" || cmd === "toggle_code_fold") {
      if (block.type !== "code") return;
      if (cmd === "toggle_code_wrap") block.wrap = !block.wrap;
      else block.folded = !block.folded;
      rerenderBlock(block.id);
      notifyActiveCodeState(block);
      return;
    }

    pushHistorySnapshot(true);

    if (/^h[1-6]$/.test(cmd)) {
      const lvl = parseInt(cmd.slice(1), 10);
      syncBlockModelFromDom(block.id);
      if (block.type === "heading" && block.level === lvl) {
        block.type = "paragraph";
        delete block.level;
      } else if (block.type === "paragraph" || block.type === "heading" || block.type === "quote") {
        block.type = "heading";
        block.level = lvl;
      } else {
        insertBlockAfter(block.id, { id: newBlockId(), type: "heading", level: lvl, text: "", dirty: true });
        return;
      }
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true);
      markDocumentDirty();
      return;
    }

    if (cmd === "paragraph") {
      syncBlockModelFromDom(block.id);
      if (block.type === "heading" || block.type === "quote") {
        block.type = "paragraph";
        block.dirty = true;
        rerenderBlock(block.id);
        focusBlock(block.id, true);
        markDocumentDirty();
      }
      return;
    }

    if (cmd === "quote") {
      syncBlockModelFromDom(block.id);
      if (block.type === "quote") {
        block.type = "paragraph";
      } else if (block.type === "paragraph" || block.type === "heading") {
        block.type = "quote";
      } else {
        insertBlockAfter(block.id, { id: newBlockId(), type: "quote", text: "", dirty: true });
        return;
      }
      block.dirty = true;
      rerenderBlock(block.id);
      focusBlock(block.id, true);
      markDocumentDirty();
      return;
    }

    if (cmd === "bullet_list" || cmd === "ordered_list" || cmd === "task_list") {
      const kind = cmd === "task_list" ? "task" : (cmd === "ordered_list" ? "ordered" : "bullet");
      syncBlockModelFromDom(block.id);
      if (block.type === "paragraph" || block.type === "heading") {
        const txt = block.text || "";
        block.type = "list";
        block.listKind = kind;
        block.items = [{ kind, indent: 0, checked: false, text: txt, marker: kind === "ordered" ? "1." : "-" }];
        block.dirty = true;
        rerenderBlock(block.id);
        focusBlock(block.id, true, 0);
        markDocumentDirty();
      } else if (block.type === "list") {
        for (const it of block.items) it.kind = kind;
        block.listKind = kind;
        block.dirty = true;
        rerenderBlock(block.id);
        focusBlock(block.id, true, state.activeListItemIdx || 0);
        markDocumentDirty();
      } else {
        insertBlockAfter(block.id, {
          id: newBlockId(),
          type: "list",
          listKind: kind,
          items: [{ kind, indent: 0, checked: false, text: "", marker: kind === "ordered" ? "1." : "-" }],
          dirty: true
        });
      }
      return;
    }

    const replaceEmptyPara = (block.type === "paragraph" && !(block.text || "").trim());

    if (cmd === "code_block") {
      const nb = { id: replaceEmptyPara ? block.id : newBlockId(), type: "code", lang: arg || "", code: "", wrap: false, folded: false, dirty: true };
      if (replaceEmptyPara) {
        Object.assign(block, nb);
        rerenderBlock(block.id);
        focusBlock(block.id, false);
        markDocumentDirty();
      } else {
        insertBlockAfter(block.id, nb);
      }
      return;
    }

    if (cmd === "table") {
      const nb = {
        id: replaceEmptyPara ? block.id : newBlockId(),
        type: "table",
        headers: ["列 1", "列 2", "列 3"],
        aligns: ["left", "left", "left"],
        rows: [["", "", ""], ["", "", ""]],
        dirty: true
      };
      if (replaceEmptyPara) {
        Object.assign(block, nb);
        rerenderBlock(block.id);
        focusBlock(block.id, false);
        markDocumentDirty();
      } else {
        insertBlockAfter(block.id, nb);
      }
      return;
    }

    if (cmd === "hr") {
      const hrBlock = { id: newBlockId(), type: "hr", dirty: true };
      const afterHr = insertBlockAfter(block.id, hrBlock, false);
      insertBlockAfter(afterHr.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
      return;
    }

    if (cmd === "math_block") {
      const nb = {
        id: replaceEmptyPara ? block.id : newBlockId(),
        type: "math",
        tex: "\\sum_{i=1}^{n} x_i = \\frac{n(n+1)}{2}",
        dirty: true
      };
      let target;
      if (replaceEmptyPara) {
        Object.assign(block, nb);
        rerenderBlock(block.id);
        markDocumentDirty();
        target = block;
      } else {
        target = insertBlockAfter(block.id, nb, false);
      }
      const el = dom.richRoot.querySelector('[data-block-id="' + target.id + '"] .zw-math-block');
      if (el) el.click();
      return;
    }

    if (cmd === "mermaid") {
      const nb = {
        id: replaceEmptyPara ? block.id : newBlockId(),
        type: "mermaid",
        lang: "mermaid",
        code: "flowchart LR\n  A[需求分析] --> B{方案评审}\n  B -->|通过| C[开发落地]\n  B -->|调整| A",
        viewMode: "split",
        dirty: true
      };
      if (replaceEmptyPara) {
        Object.assign(block, nb);
        rerenderBlock(block.id);
        focusBlock(block.id, true);
        markDocumentDirty();
      } else {
        insertBlockAfter(block.id, nb, true);
      }
    }
  }

  function insertImageAsset(alt, relativePath) {
    if (!relativePath) return;
    pushHistorySnapshot(true);
    if (state.mode === "source") {
      insertSourceBlock("![" + (alt || "") + "](" + relativePath + ")");
      flushShadowDraftNow();
      return;
    }
    const anchor = resolveTargetBlock();
    const imgBlock = { id: newBlockId(), type: "image", alt: alt || "", src: relativePath, dirty: true };
    if (anchor && anchor.type === "paragraph" && !(anchor.text || "").trim()) {
      Object.assign(anchor, imgBlock, { id: anchor.id });
      rerenderBlock(anchor.id);
      insertBlockAfter(anchor.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
    } else if (anchor) {
      const inserted = insertBlockAfter(anchor.id, imgBlock, false);
      insertBlockAfter(inserted.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
    } else {
      state.blocks.push(imgBlock);
      renderAllRichBlocks();
      markDocumentDirty();
    }
    flushShadowDraftNow();
  }

  function notifyActiveCodeState(block) {
    const isCode = !!(block && block.type === "code");
    postHost({
      type: "active_code_changed",
      active: isCode,
      wrap: isCode ? !!block.wrap : false,
      folded: isCode ? !!block.folded : false
    });
  }

  // =========================================================================
  // Rich Clipboard Paste (Image -> Native Asset, HTML -> Clean GFM)
  // =========================================================================
  function htmlNodeToMarkdown(node) {
    if (node.nodeType === Node.TEXT_NODE) {
      return node.nodeValue || "";
    }
    if (node.nodeType !== Node.ELEMENT_NODE) return "";
    const tag = node.tagName.toLowerCase();
    if (tag === "script" || tag === "style" || tag === "meta") return "";
    if (tag === "br") return "\n";
    if (tag === "hr") return "\n\n---\n\n";
    if (/^h[1-6]$/.test(tag)) {
      const lvl = parseInt(tag.slice(1), 10);
      return "\n\n" + "#".repeat(lvl) + " " + (node.textContent || "").trim() + "\n\n";
    }
    if (tag === "pre") {
      const codeEl = node.querySelector("code");
      const langClass = (codeEl && codeEl.className) || node.className || "";
      const lm = langClass.match(/language-([A-Za-z0-9_+-]+)/);
      const lang = lm ? lm[1] : "";
      const raw = (codeEl ? codeEl.textContent : node.textContent) || "";
      return "\n\n```" + lang + "\n" + raw.replace(/\n$/, "") + "\n```\n\n";
    }
    if (tag === "code") {
      return "`" + (node.textContent || "") + "`";
    }
    if (tag === "strong" || tag === "b") {
      const inner = Array.from(node.childNodes).map(htmlNodeToMarkdown).join("").trim();
      return inner ? "**" + inner + "**" : "";
    }
    if (tag === "em" || tag === "i") {
      const inner = Array.from(node.childNodes).map(htmlNodeToMarkdown).join("").trim();
      return inner ? "*" + inner + "*" : "";
    }
    if (tag === "del" || tag === "s" || tag === "strike") {
      const inner = Array.from(node.childNodes).map(htmlNodeToMarkdown).join("").trim();
      return inner ? "~~" + inner + "~~" : "";
    }
    if (tag === "a") {
      const href = node.getAttribute("href") || "";
      const label = (node.textContent || "").trim() || href;
      return href ? "[" + label + "](" + href + ")" : label;
    }
    if (tag === "blockquote") {
      const inner = Array.from(node.childNodes).map(htmlNodeToMarkdown).join("").trim();
      return "\n\n" + inner.split(/\r?\n/).map((l) => "> " + l).join("\n") + "\n\n";
    }
    if (tag === "ul" || tag === "ol") {
      const ordered = tag === "ol";
      const lines = [];
      let n = 1;
      Array.from(node.children).forEach((li) => {
        if (li.tagName && li.tagName.toLowerCase() === "li") {
          const cb = li.querySelector('input[type="checkbox"]');
          const txt = Array.from(li.childNodes)
            .filter((c) => !(c.nodeType === 1 && c.tagName.toLowerCase() === "input"))
            .map(htmlNodeToMarkdown)
            .join("")
            .replace(/\s+\n/g, " ")
            .trim();
          if (cb) lines.push("- [" + (cb.checked ? "x" : " ") + "] " + txt);
          else if (ordered) { lines.push(n + ". " + txt); n++; }
          else lines.push("- " + txt);
        }
      });
      return "\n\n" + lines.join("\n") + "\n\n";
    }
    if (tag === "table") {
      const rows = Array.from(node.querySelectorAll("tr")).map((tr) =>
        Array.from(tr.querySelectorAll("th,td")).map((c) => escapeTableCell(c.textContent || ""))
      ).filter((r) => r.length > 0);
      if (rows.length === 0) return "";
      const cols = Math.max(...rows.map((r) => r.length));
      const padRow = (r) => {
        const a = r.slice();
        while (a.length < cols) a.push("");
        return "| " + a.join(" | ") + " |";
      };
      const hdr = padRow(rows[0]);
      const sep = "| " + Array(cols).fill(":---").join(" | ") + " |";
      const body = rows.slice(1).map(padRow);
      return "\n\n" + [hdr, sep].concat(body).join("\n") + "\n\n";
    }
    const inner = Array.from(node.childNodes).map(htmlNodeToMarkdown).join("");
    if (tag === "p" || tag === "div" || tag === "section" || tag === "article") {
      return "\n\n" + inner.trim() + "\n\n";
    }
    return inner;
  }

  function convertClipboardHtmlToMarkdown(html) {
    try {
      const doc = new DOMParser().parseFromString(html, "text/html");
      if (!doc || !doc.body) return "";
      return htmlNodeToMarkdown(doc.body)
        .replace(/\n{3,}/g, "\n\n")
        .trim();
    } catch (_) {
      return "";
    }
  }

  function copyTextFallback(text) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).catch(() => {});
    }
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand("copy"); } catch (_) {}
    document.body.removeChild(ta);
  }

  // =========================================================================
  // In-Document Find (CSS Custom Highlight API + Source Selection)
  // =========================================================================
  function clearFindHighlights() {
    state.find.ranges = [];
    state.find.sourceOffsets = [];
    state.find.activeIndex = -1;
    if (window.CSS && CSS.highlights) {
      CSS.highlights.delete("zw-find-all");
      CSS.highlights.delete("zw-find-active");
    }
  }

  function runFind(query, caseSensitive, action) {
    if (action === "clear" || !query) {
      state.find.query = "";
      clearFindHighlights();
      postHost({ type: "find_status", count: 0, active: 0 });
      return;
    }

    const sameQuery = state.find.query === query && state.find.caseSensitive === !!caseSensitive;
    state.find.query = query;
    state.find.caseSensitive = !!caseSensitive;

    if (!sameQuery || action === "update") {
      collectFindMatches(query, !!caseSensitive);
    }

    const total = state.mode === "source" ? state.find.sourceOffsets.length : state.find.ranges.length;
    if (total === 0) {
      state.find.activeIndex = -1;
      applyFindVisuals();
      postHost({ type: "find_status", count: 0, active: 0 });
      return;
    }

    if (action === "next") {
      state.find.activeIndex = (state.find.activeIndex + 1) % total;
    } else if (action === "prev") {
      state.find.activeIndex = (state.find.activeIndex - 1 + total) % total;
    } else if (state.find.activeIndex < 0 || state.find.activeIndex >= total) {
      state.find.activeIndex = 0;
    }

    applyFindVisuals();
    postHost({
      type: "find_status",
      count: total,
      active: state.find.activeIndex + 1
    });
  }

  function collectFindMatches(query, caseSensitive) {
    clearFindHighlights();
    const needle = caseSensitive ? query : query.toLowerCase();
    if (!needle) return;

    if (state.mode === "source") {
      const hay = caseSensitive ? dom.sourceArea.value : dom.sourceArea.value.toLowerCase();
      let idx = 0;
      while (idx <= hay.length - needle.length) {
        const found = hay.indexOf(needle, idx);
        if (found === -1) break;
        state.find.sourceOffsets.push({ start: found, end: found + needle.length });
        idx = found + Math.max(1, needle.length);
      }
      return;
    }

    const walker = document.createTreeWalker(dom.richRoot, NodeFilter.SHOW_TEXT);
    let node = walker.nextNode();
    while (node) {
      const val = node.nodeValue || "";
      const hay = caseSensitive ? val : val.toLowerCase();
      let idx = 0;
      while (idx <= hay.length - needle.length) {
        const found = hay.indexOf(needle, idx);
        if (found === -1) break;
        const r = document.createRange();
        r.setStart(node, found);
        r.setEnd(node, found + needle.length);
        state.find.ranges.push(r);
        idx = found + Math.max(1, needle.length);
      }
      node = walker.nextNode();
    }
  }

  function applyFindVisuals() {
    if (state.mode === "source") {
      const item = state.find.sourceOffsets[state.find.activeIndex];
      if (item) {
        dom.sourceArea.setSelectionRange(item.start, item.end);
      }
      return;
    }

    if (window.CSS && CSS.highlights && typeof Highlight !== "undefined") {
      if (state.find.ranges.length > 0) {
        CSS.highlights.set("zw-find-all", new Highlight(...state.find.ranges));
        const activeRange = state.find.ranges[state.find.activeIndex];
        if (activeRange) {
          CSS.highlights.set("zw-find-active", new Highlight(activeRange));
        }
      } else {
        CSS.highlights.delete("zw-find-all");
        CSS.highlights.delete("zw-find-active");
      }
    }

    const activeRange = state.find.ranges[state.find.activeIndex];
    if (activeRange) {
      const rect = activeRange.getBoundingClientRect();
      const sRect = dom.scroll.getBoundingClientRect();
      if (rect.top < sRect.top + 32 || rect.bottom > sRect.bottom - 32) {
        dom.scroll.scrollTop += (rect.top - sRect.top) - sRect.height * 0.35;
      }
    }
  }

  // =========================================================================
  // Document Loading, Mode Switching & Navigation Jumps
  // =========================================================================
  function applyEditorMode(nextMode, forceRichOverride) {
    if (nextMode === state.mode) {
      dom.app.setAttribute("data-mode", state.mode);
      dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
      return;
    }
    const currentMd = serializeDocument();
    state.mode = nextMode;
    dom.app.setAttribute("data-mode", nextMode);
    dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
    hideFloatingOverlays();

    if (nextMode === "source") {
      dom.richRoot.hidden = true;
      dom.sourceWrap.hidden = false;
      dom.sourceArea.readOnly = state.readOnly;
      dom.sourceArea.value = currentMd;
    } else {
      if (forceRichOverride) {
        state.autoTiered = false;
        dom.tierBanner.hidden = true;
      }
      dom.sourceWrap.hidden = true;
      dom.richRoot.hidden = false;
      const wasMutated = state.hasUserMutation;
      state.blocks = parseMarkdownToBlocks(currentMd);
      if (wasMutated) {
        for (const b of state.blocks) b.dirty = true;
      }
      renderAllRichBlocks();
      refreshHeadingNumbersAndOutline();
    }
  }

  async function handleLoadDocument(msg) {
    const gen = ++state.loadGeneration;
    // Save outgoing note state cleanly
    if (state.hasUserMutation) {
      flushShadowDraftNow();
    } else if (state.noteKey) {
      saveLruState(state.originalMarkdown);
    }

    let markdown = "";
    if (typeof msg.inline_markdown === "string") {
      markdown = msg.inline_markdown;
    } else {
      const resp = await fetch("/session/body.md?rev=" + encodeURIComponent(String(msg.revision_token || 0)), {
        cache: "no-store"
      });
      if (gen !== state.loadGeneration) return;
      markdown = await resp.text();
      if (gen !== state.loadGeneration) return;
    }

    state.docSessionId = msg.doc_session_id || 0;
    state.noteKey = msg.note_key || "";
    state.libraryId = msg.library_id || "";
    state.readOnly = !!msg.read_only;
    state.headingNumbering = msg.heading_numbering !== false;
    state.compact = !!msg.compact;
    state.requestedMode = msg.mode || "rich";
    state.hasUserMutation = false;
    state.composing = false;
    state.pendingFlush = false;
    state.originalMarkdown = markdown;
    state.activeBlockId = null;
    state.activeTablePos = null;
    clearFindHighlights();

    dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
    dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
    dom.app.setAttribute("data-compact", state.compact ? "true" : "false");

    const byteCount = utf8Len(markdown);
    let parsedBlocks = [];
    let shouldTierSource = byteCount > LARGE_DOC_BYTES;
    if (!shouldTierSource) {
      parsedBlocks = parseMarkdownToBlocks(markdown);
      if (parsedBlocks.length > LARGE_DOC_BLOCKS) shouldTierSource = true;
    }

    if (shouldTierSource && state.requestedMode !== "source") {
      state.autoTiered = true;
      state.mode = "source";
      dom.tierText.textContent = "文档较大（" + Math.round(byteCount / 1024) + " KB），已自动启用源码极速模式";
      dom.tierBanner.hidden = false;
    } else {
      state.autoTiered = false;
      state.mode = state.requestedMode;
      dom.tierBanner.hidden = true;
    }

    dom.app.setAttribute("data-mode", state.mode);

    if (state.mode === "source") {
      dom.richRoot.hidden = true;
      dom.sourceWrap.hidden = false;
      dom.sourceArea.readOnly = state.readOnly;
      dom.sourceArea.value = markdown;
      state.blocks = parsedBlocks.length ? parsedBlocks : [];
      extractSourceOutline(markdown);
    } else {
      dom.sourceWrap.hidden = true;
      dom.richRoot.hidden = false;
      state.blocks = parsedBlocks;
      renderAllRichBlocks();
      refreshHeadingNumbersAndOutline();
    }

    // Restore cached LRU history / scroll if matching clean document
    const cached = state.noteKey ? state.noteCache.get(state.noteKey) : null;
    if (cached && cached.markdown === markdown) {
      state.history = cached.history.slice();
      state.historyIndex = cached.historyIndex;
      dom.scroll.scrollTop = cached.scrollTop || 0;
    } else {
      state.history = [{ markdown, activeBlockIdx: 0, scrollTop: 0 }];
      state.historyIndex = 0;
      dom.scroll.scrollTop = 0;
    }

    notifyActiveCodeState(null);
    if (state.pendingReveal) {
      const req = state.pendingReveal;
      state.pendingReveal = null;
      revealByteRange(req.start_byte, req.end_byte, req.query);
    }
  }

  function extractSourceOutline(markdown) {
    const lines = String(markdown || "").replace(/\r\n/g, "\n").split("\n");
    const counters = [0, 0, 0, 0, 0, 0];
    const outline = [];
    let inFence = false;
    let byteOffset = 0;
    lines.forEach((line, idx) => {
      const bLen = utf8Len(line);
      if (/^ {0,3}(?:`{3,}|~{3,})/.test(line)) inFence = !inFence;
      else if (!inFence) {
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
    postHost({
      type: "outline_changed",
      doc_session_id: state.docSessionId,
      headings: outline
    });
  }

  function flashAndScrollElement(el) {
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const sRect = dom.scroll.getBoundingClientRect();
    dom.scroll.scrollTop += (rect.top - sRect.top) - 36;
    el.classList.remove("zw-block-flash");
    void el.offsetWidth;
    el.classList.add("zw-block-flash");
    setTimeout(() => el.classList.remove("zw-block-flash"), 900);
  }

  function jumpToHeading(blockIndex, byteOffset) {
    if (state.mode === "source") {
      const val = dom.sourceArea.value;
      const charPos = byteOffsetToCharIndex(val, byteOffset || 0);
      dom.sourceArea.focus();
      dom.sourceArea.setSelectionRange(charPos, charPos);
      const linesBefore = val.slice(0, charPos).split("\n").length;
      dom.scroll.scrollTop = Math.max(0, (linesBefore - 3) * 22);
      return;
    }
    if (typeof blockIndex === "number" && blockIndex >= 0 && blockIndex < state.blocks.length) {
      const b = state.blocks[blockIndex];
      const el = dom.richRoot.querySelector('[data-block-id="' + b.id + '"]');
      if (el) {
        flashAndScrollElement(el);
        return;
      }
    }
    if (typeof byteOffset === "number") {
      revealByteRange(byteOffset, byteOffset, "");
    }
  }

  function byteOffsetToCharIndex(str, targetByte) {
    let acc = 0;
    for (let i = 0; i < str.length; i++) {
      if (acc >= targetByte) return i;
      const cp = str.codePointAt(i);
      acc += cp <= 0x7f ? 1 : (cp <= 0x7ff ? 2 : (cp <= 0xffff ? 3 : 4));
      if (cp > 0xffff) i++;
    }
    return str.length;
  }

  function revealByteRange(startByte, endByte, query) {
    if (state.mode === "source") {
      const val = dom.sourceArea.value;
      const s = byteOffsetToCharIndex(val, startByte || 0);
      const e = byteOffsetToCharIndex(val, endByte || startByte || 0);
      dom.sourceArea.focus();
      dom.sourceArea.setSelectionRange(s, Math.max(s, e));
      return;
    }
    let acc = 0;
    const nlLen = state.lineEnding.length;
    let matchedBlock = state.blocks[0] || null;
    for (const b of state.blocks) {
      const bLen = utf8Len(serializeSingleBlock(b));
      if ((startByte || 0) <= acc + bLen) {
        matchedBlock = b;
        break;
      }
      acc += bLen + nlLen * 2;
    }
    if (matchedBlock) {
      const el = dom.richRoot.querySelector('[data-block-id="' + matchedBlock.id + '"]');
      flashAndScrollElement(el);
    }
    if (query) {
      runFind(query, false, "update");
    }
  }

  // =========================================================================
  // Event Listeners & Global Bridge Entrypoints
  // =========================================================================
  function bindEvents() {
    // IME composition tracking
    document.addEventListener("compositionstart", () => {
      state.composing = true;
      postHost({ type: "ime_state", composing: true });
    });
    document.addEventListener("compositionend", (ev) => {
      state.composing = false;
      postHost({ type: "ime_state", composing: false });
      const ctx = getEditableContext(ev.target);
      if (ctx) {
        syncBlockModelFromDom(ctx.block.id);
        markBlockDirty(ctx.block);
      } else if (state.mode === "source" && ev.target === dom.sourceArea) {
        markDocumentDirty();
      }
      if (state.pendingFlush) flushShadowDraftNow();
    });

    // Rich Root Input
    dom.richRoot.addEventListener("input", (ev) => {
      if (state.composing || ev.isComposing) return;
      const ctx = getEditableContext(ev.target);
      if (!ctx) return;
      state.activeBlockId = ctx.block.id;

      if (ctx.tableCell) {
        pushHistorySnapshot(false);
        syncBlockModelFromDom(ctx.block.id);
        markBlockDirty(ctx.block);
        return;
      }

      if (ctx.listBody) {
        const idx = parseInt(ctx.listBody.getAttribute("data-item-idx") || "0", 10);
        state.activeListItemIdx = idx;
        pushHistorySnapshot(false);
        tryInlineAutoFormat(ctx.block, ctx.listBody, idx);
        if (ctx.block.items[idx]) {
          ctx.block.items[idx].text = domNodeToInlineMarkdown(ctx.listBody);
        }
        markBlockDirty(ctx.block);
        return;
      }

      if (ctx.editable) {
        if (tryBlockInputRule(ctx.block, ctx.editable)) {
          closeSlashMenu();
          return;
        }
        pushHistorySnapshot(false);
        tryInlineAutoFormat(ctx.block, ctx.editable);
        ctx.block.text = domNodeToInlineMarkdown(ctx.editable);
        markBlockDirty(ctx.block);
        updateSlashMenuState(ctx.block, ctx.editable);
      }
    });

    // Rich Root Keydown
    dom.richRoot.addEventListener("keydown", (ev) => {
      if (state.composing || ev.isComposing || ev.keyCode === 229) return;

      // Slash Menu Navigation
      if (state.slash.open) {
        const items = SLASH_ITEMS.filter((it) =>
          !state.slash.filter || it.id.indexOf(state.slash.filter) !== -1 || it.label.toLowerCase().indexOf(state.slash.filter) !== -1
        );
        if (ev.key === "ArrowDown") {
          ev.preventDefault();
          state.slash.selectedIndex = (state.slash.selectedIndex + 1) % Math.max(1, items.length);
          const blockEl = dom.richRoot.querySelector('[data-block-id="' + state.slash.blockId + '"] .zw-editable');
          if (blockEl) renderSlashMenu(items, blockEl);
          return;
        }
        if (ev.key === "ArrowUp") {
          ev.preventDefault();
          state.slash.selectedIndex = (state.slash.selectedIndex - 1 + Math.max(1, items.length)) % Math.max(1, items.length);
          const blockEl = dom.richRoot.querySelector('[data-block-id="' + state.slash.blockId + '"] .zw-editable');
          if (blockEl) renderSlashMenu(items, blockEl);
          return;
        }
        if (ev.key === "Enter" || ev.key === "Tab") {
          ev.preventDefault();
          if (items[state.slash.selectedIndex]) executeSlashItem(items[state.slash.selectedIndex]);
          return;
        }
        if (ev.key === "Escape") {
          ev.preventDefault();
          closeSlashMenu();
          return;
        }
      }

      const ctx = getEditableContext(ev.target);
      if (!ctx) return;
      state.activeBlockId = ctx.block.id;

      // Table Navigation (Tab / Shift+Tab / Enter)
      if (ctx.tableCell && ctx.block.type === "table") {
        const row = parseInt(ctx.tableCell.getAttribute("data-row") || "-1", 10);
        const col = parseInt(ctx.tableCell.getAttribute("data-col") || "0", 10);
        const cols = ctx.block.headers.length;
        if (ev.key === "Tab") {
          ev.preventDefault();
          let nr = row;
          let nc = col + (ev.shiftKey ? -1 : 1);
          if (nc >= cols) {
            nc = 0;
            nr += 1;
            if (nr >= ctx.block.rows.length) {
              pushHistorySnapshot(true);
              ctx.block.rows.push(Array(cols).fill(""));
              ctx.block.dirty = true;
              const bel = rerenderBlock(ctx.block.id);
              markDocumentDirty();
              const cell = bel && bel.querySelector('.zw-table-cell[data-row="' + nr + '"][data-col="0"]');
              if (cell) placeCaret(cell, false);
              return;
            }
          } else if (nc < 0) {
            if (nr > -1) {
              nr -= 1;
              nc = cols - 1;
            } else {
              nc = 0;
            }
          }
          const cell = ctx.blockEl.querySelector('.zw-table-cell[data-row="' + nr + '"][data-col="' + nc + '"]');
          if (cell) placeCaret(cell, true);
          return;
        }
        if (ev.key === "Enter" && !ev.shiftKey) {
          ev.preventDefault();
          const nr = row + 1;
          if (nr < ctx.block.rows.length) {
            const cell = ctx.blockEl.querySelector('.zw-table-cell[data-row="' + nr + '"][data-col="' + col + '"]');
            if (cell) placeCaret(cell, true);
          } else {
            insertBlockAfter(ctx.block.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
          }
          return;
        }
      }

      // List Key Handling
      if (ctx.listBody && ctx.block.type === "list") {
        const idx = parseInt(ctx.listBody.getAttribute("data-item-idx") || "0", 10);
        const item = ctx.block.items[idx];
        if (!item) return;

        if (ev.key === "Tab") {
          ev.preventDefault();
          pushHistorySnapshot(true);
          syncBlockModelFromDom(ctx.block.id);
          item.indent = Math.max(0, Math.min(6, (item.indent || 0) + (ev.shiftKey ? -1 : 1)));
          ctx.block.dirty = true;
          rerenderBlock(ctx.block.id);
          focusBlock(ctx.block.id, true, idx);
          markDocumentDirty();
          return;
        }

        if (ev.key === "Enter" && !ev.shiftKey) {
          ev.preventDefault();
          pushHistorySnapshot(true);
          const parts = splitEditableAtCaret(ctx.listBody);
          if (!parts.before.trim() && !parts.after.trim()) {
            // Exit list on empty item
            if ((item.indent || 0) > 0) {
              item.indent -= 1;
              ctx.block.dirty = true;
              rerenderBlock(ctx.block.id);
              focusBlock(ctx.block.id, false, idx);
              markDocumentDirty();
              return;
            }
            if (ctx.block.items.length === 1) {
              ctx.block.type = "paragraph";
              ctx.block.text = "";
              delete ctx.block.items;
              ctx.block.dirty = true;
              rerenderBlock(ctx.block.id);
              focusBlock(ctx.block.id, false);
              markDocumentDirty();
              return;
            }
            const afterItems = ctx.block.items.splice(idx + 1);
            ctx.block.items.splice(idx, 1);
            ctx.block.dirty = true;
            rerenderBlock(ctx.block.id);
            const midPara = insertBlockAfter(ctx.block.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
            if (afterItems.length > 0) {
              insertBlockAfter(midPara.id, {
                id: newBlockId(),
                type: "list",
                listKind: afterItems[0].kind,
                items: afterItems,
                dirty: true
              }, false);
            }
            return;
          }
          item.text = parts.before;
          ctx.block.items.splice(idx + 1, 0, {
            kind: item.kind,
            indent: item.indent || 0,
            checked: false,
            text: parts.after,
            marker: item.marker || "-"
          });
          ctx.block.dirty = true;
          rerenderBlock(ctx.block.id);
          focusBlock(ctx.block.id, false, idx + 1);
          markDocumentDirty();
          return;
        }

        if (ev.key === "Backspace" && isSelectionAtStart(ctx.listBody)) {
          ev.preventDefault();
          pushHistorySnapshot(true);
          syncBlockModelFromDom(ctx.block.id);
          if ((item.indent || 0) > 0) {
            item.indent -= 1;
            ctx.block.dirty = true;
            rerenderBlock(ctx.block.id);
            focusBlock(ctx.block.id, false, idx);
            markDocumentDirty();
            return;
          }
          if (idx === 0 && ctx.block.items.length === 1) {
            const keepText = item.text || "";
            ctx.block.type = "paragraph";
            ctx.block.text = keepText;
            delete ctx.block.items;
            ctx.block.dirty = true;
            rerenderBlock(ctx.block.id);
            focusBlock(ctx.block.id, false);
            markDocumentDirty();
            return;
          }
          if (idx > 0) {
            const prevLen = (ctx.block.items[idx - 1].text || "").length;
            ctx.block.items[idx - 1].text += item.text || "";
            ctx.block.items.splice(idx, 1);
            ctx.block.dirty = true;
            const bel = rerenderBlock(ctx.block.id);
            markDocumentDirty();
            const targetEl = bel && bel.querySelector('.zw-list-body[data-item-idx="' + (idx - 1) + '"]');
            if (targetEl) placeCaretAtTextOffset(targetEl, prevLen);
          }
          return;
        }
      }

      // Paragraph / Heading / Quote Enter & Backspace
      if (ctx.editable && (ctx.block.type === "paragraph" || ctx.block.type === "heading" || ctx.block.type === "quote")) {
        if (ev.key === "Enter" && !ev.shiftKey) {
          const fullText = domNodeToInlineMarkdown(ctx.editable).trim();
          // Fence / Divider / Math trigger on Enter
          if (ctx.block.type === "paragraph") {
            const fm = fullText.match(/^(`{3,}|~{3,})([A-Za-z0-9_+-]*)$/);
            if (fm) {
              ev.preventDefault();
              pushHistorySnapshot(true);
              const lang = fm[2] || "";
              if (lang.toLowerCase() === "mermaid") {
                ctx.block.type = "mermaid";
                ctx.block.lang = "mermaid";
                ctx.block.code = "flowchart LR\n  A --> B";
                ctx.block.viewMode = "split";
              } else {
                ctx.block.type = "code";
                ctx.block.lang = lang;
                ctx.block.code = "";
                ctx.block.wrap = false;
                ctx.block.folded = false;
              }
              ctx.block.dirty = true;
              rerenderBlock(ctx.block.id);
              focusBlock(ctx.block.id, true);
              markDocumentDirty();
              return;
            }
            if (fullText === "$$") {
              ev.preventDefault();
              pushHistorySnapshot(true);
              ctx.block.type = "math";
              ctx.block.tex = "";
              ctx.block.dirty = true;
              const bel = rerenderBlock(ctx.block.id);
              markDocumentDirty();
              const mb = bel && bel.querySelector(".zw-math-block");
              if (mb) mb.click();
              return;
            }
            if (/^(?:---|___|\*\*\*)$/.test(fullText)) {
              ev.preventDefault();
              pushHistorySnapshot(true);
              ctx.block.type = "hr";
              ctx.block.dirty = true;
              rerenderBlock(ctx.block.id);
              insertBlockAfter(ctx.block.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
              return;
            }
          }

          if (ctx.block.type !== "quote") {
            ev.preventDefault();
            pushHistorySnapshot(true);
            const parts = splitEditableAtCaret(ctx.editable);
            ctx.block.text = parts.before;
            ctx.block.dirty = true;
            rerenderBlock(ctx.block.id);
            insertBlockAfter(ctx.block.id, {
              id: newBlockId(),
              type: "paragraph",
              text: parts.after,
              dirty: true
            }, true);
            focusBlock(state.blocks[state.blocks.findIndex((b) => b.id === ctx.block.id) + 1].id, false);
            return;
          }
        }

        if (ev.key === "Backspace" && isSelectionAtStart(ctx.editable)) {
          if (ctx.block.type === "heading" || ctx.block.type === "quote") {
            ev.preventDefault();
            pushHistorySnapshot(true);
            syncBlockModelFromDom(ctx.block.id);
            ctx.block.type = "paragraph";
            delete ctx.block.level;
            ctx.block.dirty = true;
            rerenderBlock(ctx.block.id);
            focusBlock(ctx.block.id, false);
            markDocumentDirty();
            return;
          }
          const bIdx = state.blocks.findIndex((b) => b.id === ctx.block.id);
          if (bIdx > 0) {
            const prev = state.blocks[bIdx - 1];
            syncBlockModelFromDom(ctx.block.id);
            if (prev.type === "paragraph" || prev.type === "heading") {
              ev.preventDefault();
              pushHistorySnapshot(true);
              const joinOffset = (prev.text || "").length;
              prev.text = (prev.text || "") + (ctx.block.text || "");
              prev.dirty = true;
              state.blocks.splice(bIdx, 1);
              const curEl = dom.richRoot.querySelector('[data-block-id="' + ctx.block.id + '"]');
              if (curEl && curEl.parentNode) curEl.parentNode.removeChild(curEl);
              const prevEl = rerenderBlock(prev.id);
              markDocumentDirty();
              const ed = prevEl && prevEl.querySelector(".zw-editable");
              if (ed) placeCaretAtTextOffset(ed, joinOffset);
              return;
            }
            if (prev.type === "hr") {
              ev.preventDefault();
              pushHistorySnapshot(true);
              removeBlockById(prev.id, false);
              return;
            }
          }
        }

        // Smooth cross-block ArrowUp / ArrowDown
        if (ev.key === "ArrowUp" && isSelectionAtStart(ctx.editable)) {
          const bIdx = state.blocks.findIndex((b) => b.id === ctx.block.id);
          if (bIdx > 0) {
            ev.preventDefault();
            const prev = state.blocks[bIdx - 1];
            const lastItem = prev.type === "list" ? Math.max(0, prev.items.length - 1) : 0;
            focusBlock(prev.id, true, lastItem);
            return;
          }
        }
        if (ev.key === "ArrowDown" && isSelectionAtEnd(ctx.editable)) {
          const bIdx = state.blocks.findIndex((b) => b.id === ctx.block.id);
          if (bIdx >= 0 && bIdx + 1 < state.blocks.length) {
            ev.preventDefault();
            focusBlock(state.blocks[bIdx + 1].id, false, 0);
            return;
          }
        }
      }
    });

    // Click handling inside Rich Root (links, inline math, active block tracking, trailing space click)
    dom.richRoot.addEventListener("click", (ev) => {
      const target = ev.target;
      if (!target || !target.closest) return;

      const link = target.closest("a.zw-link");
      if (link) {
        const href = link.getAttribute("data-href") || link.getAttribute("href") || "";
        if (state.readOnly || state.mode === "reading" || ev.metaKey || ev.ctrlKey) {
          ev.preventDefault();
          if (href) postHost({ type: "open_external_url", url: href });
          return;
        }
      }

      const inlineMath = target.closest(".zw-math-inline");
      if (inlineMath && isEditableNow()) {
        ev.preventDefault();
        ev.stopPropagation();
        const blockEl = inlineMath.closest(".zw-block");
        const block = blockEl && findBlockById(blockEl.getAttribute("data-block-id"));
        openMathPopover({
          initialTex: inlineMath.getAttribute("data-tex") || "",
          displayMode: false,
          anchorRect: inlineMath.getBoundingClientRect(),
          onCommit: (nextTex) => {
            if (!block) return;
            pushHistorySnapshot(true);
            if (!nextTex) {
              inlineMath.remove();
            } else {
              inlineMath.setAttribute("data-tex", nextTex);
              inlineMath.innerHTML = texToMathML(nextTex, false);
            }
            syncBlockModelFromDom(block.id);
            markBlockDirty(block);
          }
        });
        return;
      }

      const blockEl = target.closest(".zw-block");
      if (blockEl) {
        const id = blockEl.getAttribute("data-block-id");
        state.activeBlockId = id;
        const b = findBlockById(id);
        notifyActiveCodeState(b);
      } else if (target === dom.richRoot && isEditableNow() && state.blocks.length > 0) {
        const last = state.blocks[state.blocks.length - 1];
        if (last.type === "paragraph") {
          focusBlock(last.id, true);
        } else {
          pushHistorySnapshot(true);
          insertBlockAfter(last.id, { id: newBlockId(), type: "paragraph", text: "", dirty: true }, true);
        }
      }
    });

    // Paste handler (Clipboard Images + HTML-to-GFM + Multi-block Markdown)
    document.addEventListener("paste", (ev) => {
      if (state.readOnly || state.mode === "reading") return;
      const cd = ev.clipboardData;
      if (!cd) return;

      // 1. Check clipboard image items
      const items = Array.from(cd.items || []);
      const hasImage = items.some((it) => it.kind === "file" && /^image\//i.test(it.type || ""));
      if (hasImage) {
        ev.preventDefault();
        postHost({ type: "paste_image", doc_session_id: state.docSessionId });
        return;
      }

      if (state.mode === "source") return;

      const activeEl = document.activeElement;
      if (activeEl && (activeEl.closest(".zw-code-pre") || activeEl.tagName === "TEXTAREA" || activeEl.tagName === "INPUT")) {
        // Inside code blocks or inputs, paste plain text only
        ev.preventDefault();
        const plain = cd.getData("text/plain") || "";
        document.execCommand("insertText", false, plain);
        return;
      }

      const html = cd.getData("text/html") || "";
      const plain = cd.getData("text/plain") || "";
      let mdToInsert = "";
      if (html && /<(?:h[1-6]|table|ul|ol|pre|blockquote|strong|b|em|i|code|a)\b/i.test(html)) {
        mdToInsert = convertClipboardHtmlToMarkdown(html);
      }
      if (!mdToInsert) mdToInsert = plain;
      if (!mdToInsert) return;

      ev.preventDefault();
      pushHistorySnapshot(true);

      const isMultiBlock = /\n\n|^ {0,3}(?:#{1,6}\s|```|~~~|\|.+\||[-*+]\s|\d+\.\s|>\s)/m.test(mdToInsert);
      const ctx = getEditableContext(activeEl);
      if (!isMultiBlock || !ctx || ctx.tableCell) {
        document.execCommand("insertText", false, mdToInsert.replace(/\r\n/g, "\n"));
        if (ctx) {
          if (ctx.editable) tryInlineAutoFormat(ctx.block, ctx.editable);
          syncBlockModelFromDom(ctx.block.id);
          markBlockDirty(ctx.block);
        }
        return;
      }

      const pastedBlocks = parseMarkdownToBlocks(mdToInsert);
      for (const pb of pastedBlocks) pb.dirty = true;
      const idx = state.blocks.findIndex((b) => b.id === ctx.block.id);
      if (ctx.block.type === "paragraph" && !(ctx.block.text || "").trim()) {
        state.blocks.splice(idx, 1, ...pastedBlocks);
      } else {
        syncBlockModelFromDom(ctx.block.id);
        state.blocks.splice(idx + 1, 0, ...pastedBlocks);
      }
      renderAllRichBlocks();
      const lastPasted = pastedBlocks[pastedBlocks.length - 1];
      if (lastPasted) focusBlock(lastPasted.id, true);
      markDocumentDirty();
    });

    // Source Mode Textarea Events
    dom.sourceArea.addEventListener("input", () => {
      if (state.composing) return;
      pushHistorySnapshot(false);
      markDocumentDirty();
      extractSourceOutline(dom.sourceArea.value);
    });

    dom.sourceArea.addEventListener("keydown", (ev) => {
      if (ev.key === "Tab") {
        ev.preventDefault();
        const ta = dom.sourceArea;
        const start = ta.selectionStart || 0;
        const end = ta.selectionEnd || 0;
        pushHistorySnapshot(true);
        ta.setRangeText("  ", start, end, "end");
        markDocumentDirty();
      }
    });

    // Global Editor Keyboard Shortcuts (⌘B, ⌘I, ⌘E, ⌘K, ⌘Z, ⇧⌘Z, Esc)
    document.addEventListener("keydown", (ev) => {
      if (state.composing || ev.isComposing || ev.keyCode === 229) return;
      const mod = ev.metaKey || ev.ctrlKey;
      const key = (ev.key || "").toLowerCase();

      if (ev.key === "Escape") {
        if (!dom.lightbox.hidden) { ev.preventDefault(); closeLightbox(); return; }
        if (!dom.popover.hidden) { ev.preventDefault(); closePopover(); return; }
        if (state.slash.open) { ev.preventDefault(); closeSlashMenu(); return; }
        if (!dom.bubbleBar.hidden) { dom.bubbleBar.hidden = true; return; }
        postHost({ type: "request_dismiss" });
        return;
      }

      if (!mod) return;
      if (key === "f" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        flushShadowDraftNow();
        postHost({ type: "open_find" });
        return;
      }
      if (key === "s" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        flushShadowDraftNow();
        postHost({ type: "save_now" });
        return;
      }
      if (key === "z" && !ev.altKey) {
        ev.preventDefault();
        performUndoRedo(ev.shiftKey);
        return;
      }
      if (key === "y" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        performUndoRedo(true);
        return;
      }
      if (state.readOnly) return;
      if (key === "b" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        execEditorCommand("bold");
      } else if (key === "i" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        execEditorCommand("italic");
      } else if (key === "e" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        execEditorCommand("inline_code");
      } else if (key === "k" && !ev.shiftKey && !ev.altKey) {
        ev.preventDefault();
        execEditorCommand("link");
      } else if (ev.altKey && ev.metaKey && /^[1-6]$/.test(key)) {
        ev.preventDefault();
        execEditorCommand("h" + key);
      }
    });

    // Selection & Blur Sync
    document.addEventListener("selectionchange", () => {
      updateFloatingBars();
    });

    window.addEventListener("blur", () => {
      flushShadowDraftNow();
    });

    document.addEventListener("mouseleave", () => {
      if (state.hasUserMutation && !state.composing && state.syncTimer) {
        flushShadowDraftNow();
      }
    });

    // Bubble & Table Bar Button Clicks
    dom.bubbleBar.addEventListener("mousedown", (ev) => {
      const btn = ev.target.closest("button[data-cmd]");
      if (!btn) return;
      ev.preventDefault();
      execEditorCommand(btn.getAttribute("data-cmd"));
    });

    dom.tableBar.addEventListener("mousedown", (ev) => {
      const btn = ev.target.closest("button[data-tcmd]");
      if (!btn) return;
      ev.preventDefault();
      applyTableCommand(btn.getAttribute("data-tcmd"));
    });

    // Popover & Lightbox & Tier Banner Controls
    dom.popoverClose.addEventListener("click", closePopover);
    dom.popoverCancel.addEventListener("click", closePopover);
    dom.popoverApply.addEventListener("click", () => {
      if (state.popoverAction) state.popoverAction();
    });

    dom.lightboxClose.addEventListener("click", closeLightbox);
    dom.lightbox.querySelector(".zw-lightbox-backdrop").addEventListener("click", closeLightbox);

    dom.tierForceRich.addEventListener("click", () => {
      applyEditorMode("rich", true);
    });
    dom.tierDismiss.addEventListener("click", () => {
      dom.tierBanner.hidden = true;
    });
  }

  // =========================================================================
  // Host -> Web Command Dispatcher
  // =========================================================================
  window.__zwNotesDispatch = function (rawPayload) {
    let msg = rawPayload;
    if (typeof rawPayload === "string") {
      try {
        msg = JSON.parse(rawPayload);
      } catch (_) {
        return;
      }
    }
    if (!msg || typeof msg !== "object") return;

    switch (msg.type) {
      case "load_document":
        handleLoadDocument(msg);
        break;
      case "set_theme": {
        document.documentElement.setAttribute("data-dark", msg.dark ? "true" : "false");
        if (typeof msg.compact === "boolean") {
          state.compact = msg.compact;
          dom.app.setAttribute("data-compact", msg.compact ? "true" : "false");
        }
        if (msg.vars && typeof msg.vars === "object") {
          const rootStyle = document.documentElement.style;
          for (const [k, v] of Object.entries(msg.vars)) {
            if (typeof k === "string" && k.startsWith("--zw-") && typeof v === "string") {
              rootStyle.setProperty(k, v);
            }
          }
        }
        break;
      }
      case "set_mode": {
        if (typeof msg.read_only === "boolean" && msg.read_only !== state.readOnly) {
          state.readOnly = msg.read_only;
          dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
          if (state.mode === "source") {
            dom.sourceArea.readOnly = state.readOnly;
          } else {
            const curMd = serializeDocument();
            const wasMutated = state.hasUserMutation;
            state.blocks = parseMarkdownToBlocks(curMd);
            if (wasMutated) for (const b of state.blocks) b.dirty = true;
            renderAllRichBlocks();
          }
        }
        if (typeof msg.heading_numbering === "boolean") {
          state.headingNumbering = msg.heading_numbering;
          dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
        }
        if (typeof msg.compact === "boolean") {
          state.compact = msg.compact;
          dom.app.setAttribute("data-compact", state.compact ? "true" : "false");
        }
        if (typeof msg.mode === "string" && (msg.mode === "rich" || msg.mode === "source" || msg.mode === "reading")) {
          state.requestedMode = msg.mode;
          applyEditorMode(msg.mode, msg.mode === "rich");
        }
        break;
      }
      case "exec_command":
        execEditorCommand(msg.command, msg.arg);
        break;
      case "insert_image_asset":
        if (msg.doc_session_id === state.docSessionId || !msg.doc_session_id) {
          insertImageAsset(msg.alt || "", msg.relative_path || "");
        }
        break;
      case "find":
        runFind(msg.query || "", !!msg.case_sensitive, msg.action || "update");
        break;
      case "jump_to_heading":
        jumpToHeading(msg.block_index, msg.byte_offset);
        break;
      case "reveal_range":
        revealByteRange(msg.start_byte || 0, msg.end_byte || 0, msg.query || "");
        break;
    }
  };

  window.__zwNotesFocusEditor = function () {
    if (state.mode === "source") {
      dom.sourceArea.focus();
      return;
    }
    if (state.activeBlockId && findBlockById(state.activeBlockId)) {
      focusBlock(state.activeBlockId, true);
    } else if (state.blocks.length > 0) {
      focusBlock(state.blocks[0].id, false);
    }
  };

  window.__zwNotesSerializeForTest = serializeDocument;

  bindEvents();
  postHost({ type: "ready" });
})();
