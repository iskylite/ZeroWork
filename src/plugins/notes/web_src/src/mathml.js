import { escapeHtml } from "./utils.js";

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
  bigcup: "⋃", bigcap: "⋂", bigoplus: "⊕", bigotimes: "⊗",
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

function texToMathMLInner(texInput, depth = 0) {
  const html = texToMathML(texInput, false, depth);
  const start = html.indexOf(">");
  const end = html.lastIndexOf("</math>");
  return (start !== -1 && end !== -1) ? html.slice(start + 1, end) : escapeHtml(texInput);
}

const MAX_MATH_DEPTH = 64;

/**
 * Offline TeX -> MathML Core compiler for macOS 13+ WebKit native MathML.
 */
export function texToMathML(texInput, displayMode = false, initialDepth = 0) {
  const src = String(texInput || "").trim();
  if (!src) {
    return '<math xmlns="http://www.w3.org/1998/Math/MathML"' +
      (displayMode ? ' display="block"' : "") + '><mi>□</mi></math>';
  }
  if (initialDepth >= MAX_MATH_DEPTH) {
    return '<math xmlns="http://www.w3.org/1998/Math/MathML"' +
      (displayMode ? ' display="block"' : "") + "><mtext>" + escapeHtml(src.slice(0, 64)) + "</mtext></math>";
  }
  let pos = 0;
  let recursionDepth = initialDepth;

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
    if (recursionDepth >= MAX_MATH_DEPTH) {
      const rest = src.slice(pos, pos + 32);
      pos = src.length;
      return "<mtext>" + escapeHtml(rest) + "</mtext>";
    }
    recursionDepth++;
    try {
      if (src[pos] === "{") {
        pos++;
        const inner = parseExpr("}");
        if (src[pos] === "}") pos++;
        return "<mrow>" + inner + "</mrow>";
      }
      return parseSingleAtom();
    } finally {
      recursionDepth--;
    }
  }

  function compileSub(subTex) {
    const savedPos = pos;
    const innerHtml = texToMathMLInner(subTex, recursionDepth + 1);
    pos = savedPos;
    return innerHtml;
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
          return v ? '<mspace width="0.22em"/>' : "";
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
        if (Object.prototype.hasOwnProperty.call(DOUBLE_STRUCK, txt)) return "<mi>" + DOUBLE_STRUCK[txt] + "</mi>";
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
          delim = Object.prototype.hasOwnProperty.call(TEX_SYMBOLS, dcmd) ? TEX_SYMBOLS[dcmd] : dcmd;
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
            rdelim = Object.prototype.hasOwnProperty.call(TEX_SYMBOLS, dcmd) ? TEX_SYMBOLS[dcmd] : dcmd;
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
