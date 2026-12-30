import { Schema } from "prosemirror-model";
import { tableNodes } from "prosemirror-tables";
import { sanitizeLinkUrl } from "./utils.js";

const tNodes = tableNodes({
  tableGroup: "block",
  cellContent: "inline*",
  cellAttributes: {
    align: {
      default: "left",
      getFromDOM(dom) {
        const raw = String(dom.style.textAlign || dom.getAttribute("align") || "left").trim().toLowerCase();
        return raw === "center" || raw === "right" ? raw : "left";
      },
      setDOMAttr(value, attrs) {
        const norm = String(value || "").trim().toLowerCase();
        if (norm === "center" || norm === "right") {
          attrs.style = (attrs.style || "") + "text-align:" + norm + ";";
        }
      }
    }
  }
});

// Override table toDOM slightly to match ZeroWork styling class.
tNodes.table.toDOM = () => ["table", { class: "zw-table" }, ["tbody", 0]];

const nodes = {
  doc: {
    content: "block+"
  },
  paragraph: {
    content: "inline*",
    group: "block",
    parseDOM: [{ tag: "p" }],
    toDOM() {
      return ["p", { class: "zw-p" }, 0];
    }
  },
  heading: {
    attrs: {
      level: { default: 1 }
    },
    content: "inline*",
    group: "block",
    defining: true,
    parseDOM: [
      { tag: "h1", attrs: { level: 1 } },
      { tag: "h2", attrs: { level: 2 } },
      { tag: "h3", attrs: { level: 3 } },
      { tag: "h4", attrs: { level: 4 } },
      { tag: "h5", attrs: { level: 5 } },
      { tag: "h6", attrs: { level: 6 } }
    ],
    toDOM(node) {
      const lvl = Math.max(1, Math.min(6, node.attrs.level || 1));
      return ["h" + lvl, { class: "zw-h" }, 0];
    }
  },
  blockquote: {
    content: "block+",
    group: "block",
    defining: true,
    parseDOM: [{ tag: "blockquote" }],
    toDOM() {
      return ["blockquote", { class: "zw-quote" }, 0];
    }
  },
  callout: {
    attrs: {
      variant: { default: "note" }
    },
    content: "block+",
    group: "block",
    defining: true,
    parseDOM: [
      {
        tag: "div.zw-callout[data-variant]",
        getAttrs(dom) {
          const v = (dom.getAttribute("data-variant") || "note").toLowerCase();
          return { variant: ["note", "tip", "important", "warning", "caution"].includes(v) ? v : "note" };
        }
      }
    ],
    toDOM(node) {
      return ["div", { class: "zw-callout", "data-variant": node.attrs.variant || "note" }, 0];
    }
  },
  toggle_block: {
    attrs: {
      open: { default: true }
    },
    content: "toggle_summary block+",
    group: "block",
    defining: true,
    parseDOM: [
      {
        tag: "details",
        getAttrs(dom) {
          return { open: dom.hasAttribute("open") };
        }
      },
      {
        tag: "div.zw-toggle-card",
        getAttrs(dom) {
          return { open: dom.getAttribute("data-open") !== "false" };
        }
      }
    ],
    toDOM(node) {
      return ["div", { class: "zw-toggle-card", "data-open": node.attrs.open ? "true" : "false" }, 0];
    }
  },
  toggle_summary: {
    content: "inline*",
    defining: true,
    parseDOM: [{ tag: "summary" }, { tag: "div.zw-toggle-summary" }],
    toDOM() {
      return ["div", { class: "zw-toggle-summary" }, 0];
    }
  },
  horizontal_rule: {
    group: "block",
    parseDOM: [{ tag: "hr" }],
    toDOM() {
      return ["div", { class: "zw-hr-wrap", contenteditable: "false" }, ["hr", { class: "zw-hr" }]];
    }
  },
  code_block: {
    attrs: {
      lang: { default: "" },
      wrap: { default: false },
      folded: { default: false }
    },
    content: "text*",
    marks: "",
    group: "block",
    code: true,
    defining: true,
    parseDOM: [
      {
        tag: "pre",
        preserveWhitespace: "full",
        getAttrs(dom) {
          const code = dom.querySelector("code");
          const cls = (code && code.className) || dom.className || "";
          const m = cls.match(/language-([A-Za-z0-9_+-]+)/);
          return {
            lang: dom.getAttribute("data-lang") || (m ? m[1] : ""),
            wrap: dom.getAttribute("data-wrap") === "true",
            folded: dom.getAttribute("data-folded") === "true"
          };
        }
      }
    ],
    toDOM(node) {
      return [
        "pre",
        {
          class: "zw-code-pre",
          "data-lang": node.attrs.lang || "",
          "data-wrap": node.attrs.wrap ? "true" : "false",
          "data-folded": node.attrs.folded ? "true" : "false"
        },
        ["code", 0]
      ];
    }
  },
  mermaid_block: {
    attrs: {
      code: { default: "" },
      viewMode: { default: "preview" }
    },
    group: "block",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "div.zw-mermaid-card[data-mermaid]",
        getAttrs(dom) {
          return {
            code: dom.getAttribute("data-mermaid") || "",
            viewMode: dom.getAttribute("data-view-mode") || "preview"
          };
        }
      }
    ],
    toDOM(node) {
      return [
        "div",
        {
          class: "zw-mermaid-card",
          "data-mermaid": node.attrs.code || "",
          "data-view-mode": node.attrs.viewMode || "preview"
        }
      ];
    }
  },
  math_block: {
    attrs: {
      tex: { default: "" }
    },
    group: "block",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "div.zw-math-block[data-tex]",
        getAttrs(dom) {
          return { tex: dom.getAttribute("data-tex") || "" };
        }
      }
    ],
    toDOM(node) {
      return ["div", { class: "zw-math-block", "data-tex": node.attrs.tex || "" }];
    }
  },
  html_comment: {
    attrs: {
      text: { default: "" }
    },
    group: "block",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "div.zw-comment-block",
        getAttrs(dom) {
          return { text: dom.textContent || "" };
        }
      }
    ],
    toDOM(node) {
      return ["div", { class: "zw-comment-block" }, node.attrs.text || ""];
    }
  },
  image_block: {
    attrs: {
      src: { default: "" },
      alt: { default: "" },
      width: { default: null }
    },
    group: "block",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "div.zw-image-card[data-src]",
        getAttrs(dom) {
          const w = parseInt(dom.getAttribute("data-width") || "", 10);
          return {
            src: dom.getAttribute("data-src") || "",
            alt: dom.getAttribute("data-alt") || "",
            width: Number.isFinite(w) && w >= 60 ? w : null
          };
        }
      }
    ],
    toDOM(node) {
      const attrs = {
        class: "zw-image-card",
        "data-src": node.attrs.src || "",
        "data-alt": node.attrs.alt || ""
      };
      if (node.attrs.width) attrs["data-width"] = String(node.attrs.width);
      return ["div", attrs];
    }
  },
  image_row: {
    attrs: {
      items: { default: [] },
      ratio: { default: 50 }
    },
    group: "block",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "div.zw-image-row[data-items]",
        getAttrs(dom) {
          try {
            const parsed = JSON.parse(dom.getAttribute("data-items") || "[]");
            if (Array.isArray(parsed) && parsed.length >= 2) {
              const rawRatio = parseInt(dom.getAttribute("data-ratio") || "50", 10);
              const ratio = Number.isFinite(rawRatio) ? Math.max(20, Math.min(80, rawRatio)) : 50;
              return {
                items: parsed.slice(0, 2).map((it) => ({
                  src: String(it.src || ""),
                  alt: String(it.alt || "")
                })),
                ratio
              };
            }
          } catch (_) {}
          return false;
        }
      }
    ],
    toDOM(node) {
      const ratio = Number.isFinite(Number(node.attrs.ratio))
        ? Math.max(20, Math.min(80, Math.round(Number(node.attrs.ratio))))
        : 50;
      const attrs = {
        class: "zw-image-row",
        "data-items": JSON.stringify(node.attrs.items || [])
      };
      if (ratio !== 50) attrs["data-ratio"] = String(ratio);
      return ["div", attrs];
    }
  },
  bullet_list: {
    content: "list_item+",
    group: "block",
    parseDOM: [{ tag: "ul:not(.zw-task-list)" }],
    toDOM() {
      return ["ul", { class: "zw-pm-ul" }, 0];
    }
  },
  ordered_list: {
    attrs: {
      order: { default: 1 }
    },
    content: "list_item+",
    group: "block",
    parseDOM: [
      {
        tag: "ol",
        getAttrs(dom) {
          return { order: dom.hasAttribute("start") ? Number(dom.getAttribute("start")) || 1 : 1 };
        }
      }
    ],
    toDOM(node) {
      return node.attrs.order === 1
        ? ["ol", { class: "zw-pm-ol" }, 0]
        : ["ol", { class: "zw-pm-ol", start: node.attrs.order }, 0];
    }
  },
  task_list: {
    content: "task_item+",
    group: "block",
    parseDOM: [{ tag: "ul.zw-task-list" }],
    toDOM() {
      return ["ul", { class: "zw-task-list" }, 0];
    }
  },
  list_item: {
    content: "paragraph block*",
    defining: true,
    parseDOM: [{ tag: "li:not(.zw-task-item)" }],
    toDOM() {
      return ["li", { class: "zw-pm-li" }, 0];
    }
  },
  task_item: {
    attrs: {
      checked: { default: false }
    },
    content: "paragraph block*",
    defining: true,
    parseDOM: [
      {
        tag: "li.zw-task-item",
        getAttrs(dom) {
          return { checked: dom.getAttribute("data-checked") === "true" };
        }
      }
    ],
    toDOM(node) {
      return [
        "li",
        {
          class: "zw-task-item",
          "data-checked": node.attrs.checked ? "true" : "false"
        },
        0
      ];
    }
  },
  ...tNodes,
  text: {
    group: "inline"
  },
  hard_break: {
    inline: true,
    group: "inline",
    selectable: false,
    parseDOM: [{ tag: "br" }],
    toDOM() {
      return ["br"];
    }
  },
  inline_math: {
    attrs: {
      tex: { default: "" }
    },
    inline: true,
    group: "inline",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "span.zw-math-inline[data-tex]",
        getAttrs(dom) {
          return { tex: dom.getAttribute("data-tex") || "" };
        }
      }
    ],
    toDOM(node) {
      return [
        "span",
        {
          class: "zw-math-inline",
          contenteditable: "false",
          "data-tex": node.attrs.tex || ""
        }
      ];
    }
  },
  inline_image: {
    attrs: {
      src: { default: "" },
      alt: { default: "" },
      width: { default: null }
    },
    inline: true,
    group: "inline",
    atom: true,
    selectable: true,
    parseDOM: [
      {
        tag: "img[src]",
        getAttrs(dom) {
          const w = parseInt(dom.getAttribute("data-width") || dom.getAttribute("width") || "", 10);
          return {
            src: dom.getAttribute("data-rel") || dom.getAttribute("src") || "",
            alt: dom.getAttribute("alt") || "",
            width: Number.isFinite(w) && w >= 60 ? w : null
          };
        }
      }
    ],
    toDOM(node) {
      const attrs = {
        class: "zw-inline-img",
        src: node.attrs.src || "",
        alt: node.attrs.alt || "",
        "data-rel": node.attrs.src || ""
      };
      if (node.attrs.width) attrs["data-width"] = String(node.attrs.width);
      return ["img", attrs];
    }
  }
};

const marks = {
  link: {
    attrs: {
      href: { default: "" },
      title: { default: null }
    },
    inclusive: false,
    parseDOM: [
      {
        tag: "a[href]",
        getAttrs(dom) {
          return {
            href: dom.getAttribute("data-href") || dom.getAttribute("href") || "",
            title: dom.getAttribute("title")
          };
        }
      }
    ],
    toDOM(node) {
      const rawHref = node.attrs.href || "";
      const safeHref = sanitizeLinkUrl(rawHref) || "#";
      const attrs = {
        class: "zw-link",
        href: safeHref,
        "data-href": rawHref
      };
      if (node.attrs.title) attrs.title = node.attrs.title;
      return ["a", attrs, 0];
    }
  },
  strong: {
    parseDOM: [
      { tag: "strong" },
      { tag: "b", getAttrs: (node) => node.style.fontWeight !== "normal" && null },
      { style: "font-weight=400", clearMark: (m) => m.type.name === "strong" },
      { style: "font-weight", getAttrs: (value) => /^(bold(er)?|[5-9]\d{2,})$/.test(value) && null }
    ],
    toDOM() {
      return ["strong", 0];
    }
  },
  em: {
    parseDOM: [
      { tag: "i" },
      { tag: "em" },
      { style: "font-style=italic" },
      { style: "font-style=normal", clearMark: (m) => m.type.name === "em" }
    ],
    toDOM() {
      return ["em", 0];
    }
  },
  strike: {
    parseDOM: [
      { tag: "s" },
      { tag: "del" },
      { tag: "strike" },
      { style: "text-decoration=line-through" }
    ],
    toDOM() {
      return ["del", 0];
    }
  },
  code: {
    code: true,
    parseDOM: [{ tag: "code" }],
    toDOM() {
      return ["code", { class: "zw-inline-code" }, 0];
    }
  },
  highlight: {
    parseDOM: [{ tag: "mark" }],
    toDOM() {
      return ["mark", { class: "zw-mark-hl" }, 0];
    }
  }
};

export const notesSchema = new Schema({ nodes, marks });
