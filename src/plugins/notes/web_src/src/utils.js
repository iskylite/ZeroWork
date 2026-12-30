export function utf8Len(str) {
  const s = String(str || "");
  let bytes = 0;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code <= 0x7f) {
      bytes += 1;
    } else if (code <= 0x7ff) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < s.length) {
      const next = s.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

export function createTextStatsAccumulator() {
  return { chars: 0, words: 0, inLatin: false };
}

export function addTextToStats(acc, text) {
  const s = String(text || "");
  let inLatin = acc.inLatin;
  let chars = acc.chars;
  let words = acc.words;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    const isSpace =
      code === 32 || code === 9 || code === 10 || code === 13 ||
      code === 12 || code === 11 || code === 160 || code === 0x3000;
    if (isSpace) {
      inLatin = false;
      continue;
    }
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < s.length) {
      const next = s.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        chars += 1;
        inLatin = false;
        i += 1;
        continue;
      }
    }
    chars += 1;
    const isCjk =
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3040 && code <= 0x30ff) ||
      (code >= 0xac00 && code <= 0xd7af);
    if (isCjk) {
      words += 1;
      inLatin = false;
    } else if (
      (code >= 65 && code <= 90) ||
      (code >= 97 && code <= 122) ||
      (code >= 48 && code <= 57) ||
      code === 95 || code === 39 || code === 45
    ) {
      if (!inLatin) {
        words += 1;
        inLatin = true;
      }
    } else {
      inLatin = false;
    }
  }
  acc.chars = chars;
  acc.words = words;
  acc.inLatin = inLatin;
}

export function finalizeTextStats(acc) {
  const words = acc.words;
  return {
    chars: acc.chars,
    words,
    readingMinutes: words > 0 ? Math.max(1, Math.ceil(words / 350)) : 0
  };
}

export function countTextStats(text) {
  const acc = createTextStatsAccumulator();
  addTextToStats(acc, text);
  return finalizeTextStats(acc);
}

/**
 * Binary-search the last heading index whose top coordinate <= thresholdY.
 */
export function findActiveHeadingIndex(headings, getTopFn, thresholdY) {
  const len = headings ? headings.length : 0;
  if (len === 0) return 0;
  let lo = 0;
  let hi = len - 1;
  let ans = 0;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const top = getTopFn(headings[mid], mid);
    if (typeof top === "number" && Number.isFinite(top) && top <= thresholdY) {
      ans = mid;
      lo = mid + 1;
    } else if (typeof top === "number" && Number.isFinite(top)) {
      hi = mid - 1;
    } else {
      // Missing element falls back safely toward earlier heading
      hi = mid - 1;
    }
  }
  return ans;
}

/**
 * Build a safe, non-empty .txt filename for downloading a code block.
 */
export function buildCodeDownloadFilename(docTitle, lang) {
  const sanitizeStem = (raw, maxLen) => {
    let s = String(raw || "")
      .replace(/[\/\\:*?"<>|\x00-\x1f\x7f]/g, " ")
      .replace(/\s+/g, " ")
      .trim();
    while (s.startsWith(".") || s.startsWith("~")) s = s.slice(1).trim();
    if (s.length > maxLen) s = s.slice(0, maxLen).trim();
    while (s.endsWith(".") || s.endsWith(" ")) s = s.slice(0, -1);
    return s;
  };
  let stem = sanitizeStem(docTitle, 40) || "code";
  const rawLang = String(lang || "").trim().toLowerCase();
  let langSeg = "";
  if (rawLang && rawLang !== "plain text" && rawLang !== "plaintext" && rawLang !== "text" && rawLang !== "txt") {
    langSeg = rawLang
      .replace(/\+/g, "p")
      .replace(/#/g, "sharp")
      .replace(/[^a-z0-9_-]+/g, "")
      .slice(0, 16);
  }
  if (langSeg) {
    const lowerStem = stem.toLowerCase();
    if (!lowerStem.endsWith("-" + langSeg) && lowerStem !== langSeg) {
      stem = `${stem}-${langSeg}`;
    }
  }
  return `${stem}.txt`;
}

export function byteOffsetToCharIndex(str, targetByte) {
  const s = String(str || "");
  let acc = 0;
  for (let i = 0; i < s.length; i++) {
    if (acc >= targetByte) return i;
    const cp = s.codePointAt(i);
    acc += cp <= 0x7f ? 1 : (cp <= 0x7ff ? 2 : (cp <= 0xffff ? 3 : 4));
    if (cp > 0xffff) i++;
  }
  return s.length;
}

export function escapeHtml(str) {
  return String(str || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function sanitizeLinkUrl(raw) {
  const s = String(raw || "").trim();
  if (!s) return "";
  if (/^(?:https?:|mailto:|#|\/|\.\.?\/)/i.test(s)) return s;
  const colon = s.indexOf(":");
  if (colon === -1) return s;
  const slash = s.search(/[/?#]/);
  if (slash !== -1 && slash < colon) return s;
  return "";
}

export function isAssetRelativePath(src) {
  return /^assets\/[0-9a-f]{64}\.(?:png|jpg)$/.test(src || "");
}

export function isSafeRelativeImagePath(src) {
  const s = String(src || "").trim();
  if (!s || s.startsWith("/") || s.includes("\\") || s.includes("\0") || s.includes(":")) return false;
  const clean = s.split(/[?#]/)[0];
  if (!clean) return false;
  const parts = clean.split("/");
  return parts.every((p) => p !== "..") && parts.some((p) => p.length > 0 && p !== ".");
}

export function resolveImageUrl(src, libraryId) {
  if (!src) return "";
  if (isAssetRelativePath(src) && libraryId) {
    return "zw-note-asset://" + encodeURIComponent(libraryId) + "/" + src;
  }
  if (libraryId && libraryId.startsWith("ext-") && isSafeRelativeImagePath(src)) {
    const clean = src.split(/[?#]/)[0].replace(/^(?:\.\/)+/, "");
    const encoded = clean.split("/").map((seg) => encodeURIComponent(seg)).join("/");
    return "zw-note-asset://" + encodeURIComponent(libraryId) + "/" + encoded;
  }
  return src;
}

export function unresolveImageUrl(url, fallbackRel) {
  if (fallbackRel && (isAssetRelativePath(fallbackRel) || isSafeRelativeImagePath(fallbackRel))) return fallbackRel;
  if (!url) return "";
  const prefix = "zw-note-asset://";
  if (url.startsWith(prefix)) {
    const rest = url.slice(prefix.length);
    const slash = rest.indexOf("/");
    if (slash !== -1) return rest.slice(slash + 1);
  }
  return url;
}

export function copyTextFallback(text) {
  if (typeof navigator !== "undefined" && navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).catch(() => {});
  }
  if (typeof document === "undefined") return;
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.style.position = "fixed";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  try {
    document.execCommand("copy");
  } catch (_) {}
  document.body.removeChild(ta);
}
