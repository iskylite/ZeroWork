const CODE_KEYWORDS = new Set([
  "const", "var", "let", "fn", "pub", "return", "if", "else", "while", "for",
  "switch", "break", "continue", "struct", "enum", "union", "error", "try",
  "catch", "defer", "errdefer", "orelse", "and", "or", "true", "false", "null",
  "undefined", "void", "import", "from", "export", "default", "class", "function",
  "async", "await", "def", "elif", "None", "True", "False", "impl", "trait",
  "match", "mut", "use", "mod", "package", "type", "interface", "go", "select",
  "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "GROUP", "ORDER", "BY"
]);

const MAX_HIGHLIGHT_LEN = 32000;

/**
 * Tokenize code block text into decoration ranges for ProseMirror code_block nodes.
 */
export function tokenizeCode(code) {
  const src = String(code || "");
  if (!src || src.length > MAX_HIGHLIGHT_LEN) return [];
  const tokenRe = /(\/\/[^\n]*|#[^\n]*|\/\*[\s\S]*?\*\/)|("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|\b(\d+(?:\.\d+)?)\b|\b([A-Za-z_@][A-Za-z0-9_]*)\b/g;
  const tokens = [];
  let m;
  while ((m = tokenRe.exec(src)) !== null) {
    const from = m.index;
    const to = tokenRe.lastIndex;
    if (to <= from) continue;
    if (m[1]) {
      tokens.push({ from, to, cls: "zw-tok-cmt" });
    } else if (m[2]) {
      tokens.push({ from, to, cls: "zw-tok-str" });
    } else if (m[3]) {
      tokens.push({ from, to, cls: "zw-tok-num" });
    } else if (m[4]) {
      const word = m[4];
      const nextCh = src[to];
      if (word.startsWith("@") || CODE_KEYWORDS.has(word)) {
        tokens.push({ from, to, cls: "zw-tok-kw" });
      } else if (nextCh === "(") {
        tokens.push({ from, to, cls: "zw-tok-fn" });
      }
    }
  }
  return tokens;
}
