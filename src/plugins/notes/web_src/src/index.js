import { createRichEditor } from "./rich_editor.js";
import { createSourceEditor } from "./source_editor.js";
import { createSidebar } from "./sidebar.js";
import { createNoteTransition } from "./note_transition.js";
import {
  extractOutlineFromMarkdown,
  computeOutlineSignature,
  hasLeadingHeadingNumber,
  applyHeadingNumbersToMarkdown
} from "./markdown.js";
import { texToMathML } from "./mathml.js";
import { iconSvg, setIcon } from "./icons.js";
import {
  copyTextFallback,
  countTextStats,
  findActiveHeadingIndex,
  buildCodeDownloadFilename,
  utf8Len
} from "./utils.js";

const LARGE_DOC_BYTES = 262144;
const LARGE_DOC_BLOCKS = 1500;
const LAZY_DOC_BYTES = 65536;
const LAZY_DOC_BLOCKS = 180;
const MAX_TOC_RAIL_TICKS = 64;
const DENSE_TOC_THRESHOLD = 36;
const MAX_LRU_NOTES = 16;

const STORAGE_KEYS = {
  tocMode: "zw.notes.tocMode",
  widePage: "zw.notes.widePage",
  sidebarWidth: "zw.notes.sidebarWidth"
};

const SLASH_ITEMS = [
  // 基础块
  { group: "基础块", id: "paragraph", label: "正文", hint: "⌥⌘0", icon: "paragraph", cmd: "paragraph", keywords: "text p zhengwen 正文" },
  { group: "基础块", id: "h1", label: "一级标题", hint: "#", icon: "h1", cmd: "h1", keywords: "heading1 h1 bt biaoti 标题" },
  { group: "基础块", id: "h2", label: "二级标题", hint: "##", icon: "h2", cmd: "h2", keywords: "heading2 h2 bt biaoti 标题" },
  { group: "基础块", id: "h3", label: "三级标题", hint: "###", icon: "h3", cmd: "h3", keywords: "heading3 h3 bt biaoti 标题" },
  { group: "基础块", id: "callout", label: "高亮块", hint: "> [!NOTE]", icon: "callout", cmd: "callout", keywords: "callout note tip warn info gl gaoliang 高亮 提示" },
  { group: "基础块", id: "toggle_block", label: "折叠块", hint: "details", icon: "toggle", cmd: "toggle_block", keywords: "toggle details collapse zd zhedie 折叠" },
  { group: "基础块", id: "quote", label: "引用块", hint: ">", icon: "quote", cmd: "quote", keywords: "blockquote yy yinyong 引用" },
  { group: "基础块", id: "hr", label: "分割线", hint: "---", icon: "hr", cmd: "hr", keywords: "divider line fgx fenge 分割" },
  // 列表
  { group: "列表", id: "task_list", label: "待办清单", hint: "- [ ]", icon: "todo", cmd: "task_list", keywords: "todo task check db daiban 待办" },
  { group: "列表", id: "bullet_list", label: "无序列表", hint: "-", icon: "bulletList", cmd: "bullet_list", keywords: "bullet ul wx wuxu 列表" },
  { group: "列表", id: "ordered_list", label: "有序列表", hint: "1.", icon: "orderedList", cmd: "ordered_list", keywords: "ordered ol number yx youxu 编号" },
  // 结构与代码
  { group: "结构与代码", id: "table", label: "表格 (3×3)", hint: "| | |", icon: "table", cmd: "table", keywords: "table grid bg biaoge 表格" },
  { group: "结构与代码", id: "code_block", label: "代码块", hint: "```", icon: "code", cmd: "code_block", keywords: "code pre dm daima 代码" },
  { group: "结构与代码", id: "math_block", label: "数学公式块", hint: "$$", icon: "math", cmd: "math_block", keywords: "math latex formula gs gongshi 公式" },
  { group: "结构与代码", id: "mermaid", label: "Mermaid 流程图", hint: "mermaid", icon: "mermaid", cmd: "mermaid", keywords: "mermaid diagram chart flowchart lct 流程图" },
  // 媒体
  { group: "媒体", id: "image", label: "插入本地图片…", hint: "IMG", icon: "image", cmd: "pick_image", keywords: "image img photo pic tp tupian 图片" }
];

const BLOCK_TURN_ITEMS = [
  { kind: "paragraph", label: "正文", short: "正文", hint: "⌥⌘0", icon: "paragraph" },
  { kind: "h1", label: "一级标题", short: "H1", hint: "⌥⌘1", icon: "h1" },
  { kind: "h2", label: "二级标题", short: "H2", hint: "⌥⌘2", icon: "h2" },
  { kind: "h3", label: "三级标题", short: "H3", hint: "⌥⌘3", icon: "h3" },
  { kind: "callout", label: "高亮块", short: "高亮块", hint: "", icon: "callout" },
  { kind: "toggle_block", label: "折叠块", short: "折叠块", hint: "", icon: "toggle" },
  { kind: "task_list", label: "待办清单", short: "待办", hint: "[ ]", icon: "todo" },
  { kind: "bullet_list", label: "无序列表", short: "无序", hint: "-", icon: "bulletList" },
  { kind: "ordered_list", label: "有序列表", short: "有序", hint: "1.", icon: "orderedList" },
  { kind: "quote", label: "引用块", short: "引用", hint: ">", icon: "quote" },
  { kind: "code_block", label: "代码块", short: "代码", hint: "```", icon: "code" }
];

const CALLOUT_SWATCHES = [
  { id: "note", label: "信息" },
  { id: "tip", label: "提示" },
  { id: "important", label: "重要" },
  { id: "warning", label: "注意" },
  { id: "caution", label: "警告" }
];

const dom = {
  app: document.getElementById("zw-app"),
  sidebarBackdrop: document.getElementById("zw-sidebar-backdrop"),
  sidebar: document.getElementById("zw-sidebar"),
  sidebarTitleIcon: document.getElementById("zw-sidebar-title-icon"),
  sidebarResizer: document.getElementById("zw-sidebar-resizer"),
  sidebarSearchBtn: document.getElementById("zw-sidebar-search-btn"),
  addLibBtn: document.getElementById("zw-add-lib-btn"),
  sidebarMoreBtn: document.getElementById("zw-sidebar-more-btn"),
  sidebarNewNoteBtn: document.getElementById("zw-sidebar-new-note"),
  sidebarNewNoteIcon: document.getElementById("zw-sidebar-new-note-icon"),
  sidebarSearchWrap: document.getElementById("zw-sidebar-search-wrap"),
  sidebarSearchInput: document.getElementById("zw-sidebar-search-input"),
  searchResults: document.getElementById("zw-search-results"),
  tree: document.getElementById("zw-tree"),

  btnSidebar: document.getElementById("zw-btn-sidebar"),
  breadcrumb: document.getElementById("zw-breadcrumb"),
  saveStatus: document.getElementById("zw-save-status"),
  btnModeRich: document.getElementById("zw-btn-mode-rich"),
  btnModeSource: document.getElementById("zw-btn-mode-source"),
  btnFind: document.getElementById("zw-btn-find"),
  btnLock: document.getElementById("zw-btn-lock"),
  btnToc: document.getElementById("zw-btn-toc"),
  btnVersions: document.getElementById("zw-btn-versions"),
  btnMore: document.getElementById("zw-btn-more"),
  btnImportLib: document.getElementById("zw-btn-import-lib"),
  btnOpenTab: document.getElementById("zw-btn-open-tab"),
  btnCloseFloat: document.getElementById("zw-btn-close-float"),

  tierBanner: document.getElementById("zw-tier-banner"),
  tierText: document.getElementById("zw-tier-text"),
  tierForceRich: document.getElementById("zw-tier-force-rich"),
  tierDismiss: document.getElementById("zw-tier-dismiss"),

  conflictBanner: document.getElementById("zw-conflict-banner"),
  conflictText: document.getElementById("zw-conflict-text"),
  conflictReload: document.getElementById("zw-conflict-reload"),
  conflictOverwrite: document.getElementById("zw-conflict-overwrite"),

  scratchpadFooter: document.getElementById("zw-scratchpad-footer"),
  spModeRich: document.getElementById("zw-sp-mode-rich"),
  spModeSource: document.getElementById("zw-sp-mode-source"),
  spStatus: document.getElementById("zw-sp-status"),

  findBar: document.getElementById("zw-find-bar"),
  findInput: document.getElementById("zw-find-input"),
  findCase: document.getElementById("zw-find-case"),
  findCount: document.getElementById("zw-find-count"),
  findPrev: document.getElementById("zw-find-prev"),
  findNext: document.getElementById("zw-find-next"),
  findClose: document.getElementById("zw-find-close"),

  editorPane: document.getElementById("zw-editor-pane"),
  emptyState: document.getElementById("zw-empty-state"),
  emptyNewNote: document.getElementById("zw-empty-new-note"),
  emptyNewLib: document.getElementById("zw-empty-new-lib"),

  scroll: document.getElementById("zw-scroll"),
  docStage: document.getElementById("zw-doc-stage"),
  docHeader: document.getElementById("zw-doc-header"),
  docTitle: document.getElementById("zw-doc-title"),
  docMeta: document.getElementById("zw-doc-meta"),
  richRoot: document.getElementById("zw-rich-root"),
  sourceWrap: document.getElementById("zw-source-wrap"),
  sourceHost: document.getElementById("zw-source-host"),

  tocRail: document.getElementById("zw-toc-rail"),
  toc: document.getElementById("zw-toc"),
  tocPin: document.getElementById("zw-toc-pin"),
  tocClose: document.getElementById("zw-toc-close"),
  tocList: document.getElementById("zw-toc-list"),

  versionDrawer: document.getElementById("zw-version-drawer"),
  versionArchiveBtn: document.getElementById("zw-version-archive-btn"),
  versionClose: document.getElementById("zw-version-close"),
  versionList: document.getElementById("zw-version-list"),
  versionPreview: document.getElementById("zw-version-preview"),
  versionBack: document.getElementById("zw-version-back"),
  versionSwitch: document.getElementById("zw-version-switch"),
  versionPreviewMeta: document.getElementById("zw-version-preview-meta"),
  versionPreviewTitle: document.getElementById("zw-version-preview-title"),
  versionPreviewBody: document.getElementById("zw-version-preview-body"),

  docFooterPill: document.getElementById("zw-doc-footer-pill"),
  docFooterWords: document.getElementById("zw-doc-footer-words"),
  docFooterProgress: document.getElementById("zw-doc-footer-progress"),
  btnTop: document.getElementById("zw-btn-top"),
  btnBottom: document.getElementById("zw-btn-bottom"),

  bubbleBar: document.getElementById("zw-bubble-bar"),
  bubbleTurn: document.getElementById("zw-bubble-turn"),
  tableBar: document.getElementById("zw-table-bar"),
  slashMenu: document.getElementById("zw-slash-menu"),
  dropdownMenu: document.getElementById("zw-dropdown-menu"),
  blockGutter: document.getElementById("zw-block-gutter"),
  blockAdd: document.getElementById("zw-block-add"),
  blockHandle: document.getElementById("zw-block-handle"),
  dropIndicator: document.getElementById("zw-drop-indicator"),
  blockMenu: document.getElementById("zw-block-menu"),
  popover: document.getElementById("zw-popover"),
  popoverTitle: document.getElementById("zw-popover-title"),
  popoverBody: document.getElementById("zw-popover-body"),
  popoverClose: document.getElementById("zw-popover-close"),
  popoverCancel: document.getElementById("zw-popover-cancel"),
  popoverApply: document.getElementById("zw-popover-apply"),
  lightbox: document.getElementById("zw-lightbox"),
  lightboxImg: document.getElementById("zw-lightbox-img"),
  lightboxCaption: document.getElementById("zw-lightbox-caption"),
  lightboxClose: document.getElementById("zw-lightbox-close"),
  pathTooltip: document.getElementById("zw-path-tooltip"),
  toast: document.getElementById("zw-toast")
};

function readPref(key, fallback) {
  try {
    const v = localStorage.getItem(key);
    return v === null ? fallback : v;
  } catch (_) {
    return fallback;
  }
}

function writePref(key, value) {
  try {
    localStorage.setItem(key, String(value));
  } catch (_) {}
}

const initialTocMode = readPref(STORAGE_KEYS.tocMode, "rail");
const initialWide = readPref(STORAGE_KEYS.widePage, "true") !== "false";
const initialSidebarWidth = parseInt(readPref(STORAGE_KEYS.sidebarWidth, "238"), 10);

const state = {
  docSessionId: 0,
  noteKey: "",
  libraryId: "",
  hasNote: false,
  docKind: "note",
  filePath: "",
  externalLibraries: [],
  canLock: false,
  floating: false,
  sidebarOnly: false,
  floatingSidebarOpen: false,
  createdAt: 0,
  updatedAt: 0,
  loadGeneration: 0,
  mode: "rich",
  requestedMode: "rich",
  autoTiered: false,
  readOnly: false,
  headingNumbering: true,
  compact: false,
  widePage: initialWide,
  pageWidthMode: initialWide ? "wide" : "standard",
  defaultCodeWrap: false,
  sidebarOpen: true,
  workspaceSidebarOpen: true,
  sidebarOverlay: false,
  sidebarWidth: Number.isFinite(initialSidebarWidth) ? Math.max(200, Math.min(360, Math.round(initialSidebarWidth))) : 238,
  sidebarUserSet: false,
  appliedThemeVars: new Map(),
  tocMode: ["rail", "pinned", "hidden"].includes(initialTocMode) ? initialTocMode : "rail",
  tocHoverOpen: false,
  tocHoverTimer: null,
  activeTocIdx: 0,
  tocRailIndices: [],
  lastOutlineSig: "",
  lastShowTop: false,
  lastShowBottom: false,
  lastProgressText: "",
  largeDocActive: false,
  isScrolling: false,
  scrollRaf: 0,
  scrollEndTimer: null,
  selectionUiRaf: 0,
  hoverRaf: 0,
  pendingHoverTarget: null,
  pendingHoverY: 0,
  findOpen: false,
  findCaseSensitive: false,
  headings: [],
  composing: false,
  hasUserMutation: false,
  dirtyNotified: false,
  editSeq: 0,
  lastSyncedEditSeq: 0,
  originalMarkdown: "",
  syncTimer: null,
  outlineTimer: null,
  statsTimer: null,
  titleTimer: null,
  toastTimer: null,
  pathTooltipTimer: null,
  pendingFlush: false,
  noteScrollCache: new Map(),
  slash: { open: false, filter: "", selectedIndex: 0, fromPlus: false, anchorRect: null },
  blockHandle: { hoveredIndex: -1, menuOpen: false, menuIndex: -1, dragging: false },
  dropdownOpen: false,
  dropdownAnchor: null,
  firstPaintSent: false,
  hasCompletedFirstLoad: false,
  pendingSwitch: null,
  popoverAction: null,
  pendingReveal: null
};

const noteTransition = createNoteTransition({
  editorPane: dom.editorPane,
  scroll: dom.scroll,
  docStage: dom.docStage,
  docHeader: dom.docHeader,
  richRoot: dom.richRoot,
  sourceWrap: dom.sourceWrap,
  sourceHost: dom.sourceHost,
  emptyState: dom.emptyState,
  breadcrumb: dom.breadcrumb,
  tocRail: dom.tocRail,
  toc: dom.toc,
  tocList: dom.tocList
});

function sendFirstPaintNow() {
  if (state.firstPaintSent) return;
  state.firstPaintSent = true;
  postHost({ type: "first_paint" });
}

function initStaticIcons() {
  setIcon(dom.btnSidebar, "sidebar", 15);
  setIcon(dom.sidebarTitleIcon, "library", 15);
  setIcon(dom.sidebarNewNoteIcon, "plus", 14);
  setIcon(dom.sidebarSearchBtn, "search", 14);
  setIcon(dom.addLibBtn, "plus", 15);
  if (dom.sidebarMoreBtn) setIcon(dom.sidebarMoreBtn, "more", 15);
  setIcon(dom.btnFind, "search", 14);
  setIcon(dom.btnLock, "unlock", 14);
  setIcon(dom.btnToc, "toc", 15);
  if (dom.btnVersions) setIcon(dom.btnVersions, "history", 15);
  setIcon(dom.btnMore, "more", 15);
  if (dom.btnOpenTab) setIcon(dom.btnOpenTab, "externalLink", 14);
  if (dom.btnCloseFloat) setIcon(dom.btnCloseFloat, "close", 14);
  setIcon(dom.tocPin, "pin", 13);
  setIcon(dom.tocClose, "close", 13);
  setIcon(dom.blockAdd, "plus", 14);
  setIcon(dom.blockHandle, "grip", 14);
  setIcon(dom.btnTop, "arrowUp", 13);
  if (dom.btnBottom) setIcon(dom.btnBottom, "arrowDown", 13);

  const bubbleMap = {
    bold: "bold",
    italic: "italic",
    strike: "strike",
    inline_code: "inlineCode",
    highlight: "highlight",
    link: "link",
    inline_math: "math"
  };
  dom.bubbleBar.querySelectorAll("button[data-cmd]").forEach((btn) => {
    const ic = bubbleMap[btn.getAttribute("data-cmd")];
    if (ic) setIcon(btn, ic, 14);
  });

  const tableMap = {
    align_left: "alignLeft",
    align_center: "alignCenter",
    align_right: "alignRight"
  };
  dom.tableBar.querySelectorAll("button[data-tcmd]").forEach((btn) => {
    const ic = tableMap[btn.getAttribute("data-tcmd")];
    if (ic) setIcon(btn, ic, 14);
  });
}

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

function showToast(message, isError = false) {
  if (!message) return;
  if (state.toastTimer) clearTimeout(state.toastTimer);
  dom.toast.textContent = message;
  dom.toast.setAttribute("data-error", isError ? "true" : "false");
  dom.toast.hidden = false;
  state.toastTimer = setTimeout(() => {
    dom.toast.hidden = true;
    state.toastTimer = null;
  }, isError ? 3400 : 2000);
}

function formatTimestamp(ms) {
  if (!ms || !Number.isFinite(ms)) return "";
  const d = new Date(ms);
  const pad = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function updateSaveStatus(kind) {
  if (!state.hasNote) {
    dom.saveStatus.hidden = true;
    return;
  }
  const text = state.readOnly ? "只读" : kind === "saving" ? "保存中…" : kind === "dirty" ? "未保存" : kind === "error" ? "保存失败" : "已保存";
  dom.saveStatus.hidden = false;
  dom.saveStatus.textContent = text;
  dom.saveStatus.setAttribute("data-state", state.readOnly ? "readonly" : kind === "clean" || kind === "saved" ? "saved" : kind);
  if (dom.spStatus) dom.spStatus.textContent = text;
}

function emitLayoutState() {
  postHost({
    type: "layout_state",
    sidebar_open: !!state.sidebarOpen,
    sidebar_overlay: !!state.sidebarOverlay,
    sidebar_width: state.sidebarWidth
  });
}

function applySidebarWidth(px) {
  const clamped = Math.max(200, Math.min(360, Math.round(px || 238)));
  state.sidebarWidth = clamped;
  dom.app.style.setProperty("--zw-sidebar-width", `${clamped}px`);
  return clamped;
}

function syncDualCardsAttr() {
  const dual = !state.floating && !state.sidebarOnly;
  dom.app.setAttribute("data-dual-cards", dual ? "true" : "false");
}

function setSidebarOnlyMode(enabled) {
  const next = !!enabled;
  state.sidebarOnly = next;
  dom.app.setAttribute("data-sidebar-only", next ? "true" : "false");
  if (next) {
    state.floating = false;
    state.sidebarOpen = true;
    state.sidebarOverlay = false;
    dom.app.setAttribute("data-floating", "false");
    dom.app.setAttribute("data-sidebar", "open");
    dom.app.setAttribute("data-sidebar-overlay", "false");
    dom.sidebarBackdrop.hidden = true;
    syncDualCardsAttr();
  }
}

function setFloatingSidebarActive(open) {
  state.floatingSidebarOpen = !!open;
  if (state.floating && !state.sidebarOnly) {
    dom.btnSidebar.setAttribute("data-active", state.floatingSidebarOpen ? "true" : "false");
  }
}

function setFloatingMode(nextFloating, nextFloatingSidebarOpen) {
  if (state.sidebarOnly) return;
  const wasFloating = state.floating;
  const floating = !!nextFloating;
  const changed = wasFloating !== floating;
  state.floating = floating;
  dom.app.setAttribute("data-floating", floating ? "true" : "false");
  if (typeof nextFloatingSidebarOpen === "boolean") {
    state.floatingSidebarOpen = floating && nextFloatingSidebarOpen;
  } else if (!floating) {
    state.floatingSidebarOpen = false;
  }
  if (!wasFloating && floating) {
    // Floating mode never renders an inline sidebar inside the document WebView;
    // the host mounts an independent left-extending sidebar card instead.
    state.sidebarOpen = false;
    state.sidebarOverlay = false;
  } else if (wasFloating && !floating) {
    state.sidebarOpen = state.workspaceSidebarOpen;
  }
  updateResponsiveSidebarMode();
  dom.app.setAttribute("data-sidebar", !state.floating && state.sidebarOpen ? "open" : "closed");
  dom.btnSidebar.setAttribute("data-active", state.floating ? (state.floatingSidebarOpen ? "true" : "false") : (state.sidebarOpen ? "true" : "false"));
  dom.sidebarBackdrop.hidden = !(state.sidebarOverlay && state.sidebarOpen && !state.floating);
  syncDualCardsAttr();
  if (changed && !state.floating) {
    emitLayoutState();
  }
}

function updateResponsiveSidebarMode() {
  if (state.sidebarOnly) {
    state.sidebarOverlay = false;
    dom.app.setAttribute("data-sidebar-overlay", "false");
    dom.sidebarBackdrop.hidden = true;
    syncDualCardsAttr();
    return;
  }
  const overlay = state.floating ? false : window.innerWidth < 860;
  const changed = state.sidebarOverlay !== overlay;
  const wasOverlay = state.sidebarOverlay;
  state.sidebarOverlay = overlay;
  dom.app.setAttribute("data-sidebar-overlay", overlay ? "true" : "false");
  if (changed) {
    if (overlay) {
      state.sidebarOpen = false;
    } else if (wasOverlay && !state.floating) {
      state.sidebarOpen = state.workspaceSidebarOpen;
    }
    dom.app.setAttribute("data-sidebar", !state.floating && state.sidebarOpen ? "open" : "closed");
    dom.btnSidebar.setAttribute("data-active", state.floating ? (state.floatingSidebarOpen ? "true" : "false") : (state.sidebarOpen ? "true" : "false"));
  }
  dom.sidebarBackdrop.hidden = !(overlay && state.sidebarOpen && !state.floating);
  syncDualCardsAttr();
  if (changed && !state.floating) emitLayoutState();
}

function setSidebarOpen(open, userAction = false) {
  if (state.sidebarOnly) return;
  if (state.floating) {
    if (userAction) postHost({ type: "toggle_floating_sidebar" });
    return;
  }
  state.sidebarOpen = !!open;
  if (!state.sidebarOverlay) state.workspaceSidebarOpen = state.sidebarOpen;
  if (userAction) state.sidebarUserSet = true;
  dom.app.setAttribute("data-sidebar", state.sidebarOpen ? "open" : "closed");
  dom.btnSidebar.setAttribute("data-active", state.sidebarOpen ? "true" : "false");
  dom.sidebarBackdrop.hidden = !(state.sidebarOverlay && state.sidebarOpen);
  syncDualCardsAttr();
  emitLayoutState();
}

function setWidePage(wide, persistToHost = false) {
  state.widePage = !!wide;
  state.pageWidthMode = state.widePage ? "wide" : "standard";
  dom.app.setAttribute("data-wide", state.widePage ? "true" : "false");
  document.documentElement.style.setProperty("--zw-max-width", state.widePage ? "1240px" : "780px");
  writePref(STORAGE_KEYS.widePage, state.widePage ? "true" : "false");
  if (persistToHost) {
    postHost({ type: "update_notes_pref", key: "page_width", value: state.pageWidthMode });
  }
}

function autoResizeTitle() {
  if (!dom.docTitle) return;
  dom.docTitle.style.height = "auto";
  const nextH = Math.max(36, dom.docTitle.scrollHeight);
  dom.docTitle.style.height = `${nextH}px`;
}

function isLocalDoc() {
  return state.docKind === "local_file" || state.docKind === "external_file";
}

function hidePathTooltip() {
  if (state.pathTooltipTimer) {
    clearTimeout(state.pathTooltipTimer);
    state.pathTooltipTimer = null;
  }
  if (dom.pathTooltip) dom.pathTooltip.hidden = true;
}

function showPathTooltip(anchorEl, text) {
  if (!dom.pathTooltip || !anchorEl || !text) return;
  hidePathTooltip();
  state.pathTooltipTimer = setTimeout(() => {
    state.pathTooltipTimer = null;
    if (!dom.pathTooltip) return;
    dom.pathTooltip.textContent = text;
    dom.pathTooltip.hidden = false;
    const rect = anchorEl.getBoundingClientRect();
    const tw = dom.pathTooltip.offsetWidth || 260;
    const th = dom.pathTooltip.offsetHeight || 28;
    const left = Math.max(8, Math.min(window.innerWidth - tw - 8, rect.left));
    let top = rect.bottom + 6;
    if (top + th > window.innerHeight - 8) {
      top = Math.max(8, rect.top - th - 6);
    }
    dom.pathTooltip.style.left = Math.round(left) + "px";
    dom.pathTooltip.style.top = Math.round(top) + "px";
  }, 200);
}

function syncDocAreaHeight() {
  if (!dom.editorPane) return;
  const h = dom.editorPane.clientHeight || (dom.scroll ? dom.scroll.clientHeight : 0) || window.innerHeight || 0;
  if (h > 0) {
    dom.editorPane.style.setProperty("--zw-doc-area-height", `${Math.round(h)}px`);
  }
}

function setLargeDocFlag(enabled) {
  const next = !!enabled;
  state.largeDocActive = next;
  dom.app.setAttribute("data-large-doc", next ? "true" : "false");
}

function updateScrollFooterPill() {
  if (!state.hasNote) {
    if (dom.docFooterPill) dom.docFooterPill.hidden = true;
    if (dom.btnTop) dom.btnTop.hidden = true;
    if (dom.btnBottom) dom.btnBottom.hidden = true;
    if (dom.docFooterProgress) dom.docFooterProgress.hidden = true;
    state.lastShowTop = false;
    state.lastShowBottom = false;
    state.lastProgressText = "";
    return;
  }
  let scrollTop = 0;
  let scrollHeight = 0;
  let clientHeight = 0;
  if (state.mode === "source") {
    if (sourceEditorInstance) {
      const m = sourceEditorInstance.getScrollMetrics();
      scrollTop = m.scrollTop;
      scrollHeight = m.scrollHeight;
      clientHeight = m.clientHeight;
    }
  } else {
    scrollTop = dom.scroll.scrollTop || 0;
    scrollHeight = dom.scroll.scrollHeight || 0;
    clientHeight = dom.scroll.clientHeight || 0;
  }
  const maxScroll = Math.max(0, scrollHeight - clientHeight);
  const showTop = scrollTop > 260;
  const showBottom = maxScroll > 260 && (maxScroll - scrollTop) > 120;
  const showProgress = maxScroll > clientHeight * 0.5;
  const showPill = showTop || showBottom || showProgress;

  if (dom.docFooterPill) dom.docFooterPill.hidden = !showPill;
  if (showTop !== state.lastShowTop) {
    state.lastShowTop = showTop;
    if (dom.btnTop) dom.btnTop.hidden = !showTop;
  }
  if (showBottom !== state.lastShowBottom) {
    state.lastShowBottom = showBottom;
    if (dom.btnBottom) dom.btnBottom.hidden = !showBottom;
  }
  if (dom.docFooterProgress) {
    dom.docFooterProgress.hidden = !showProgress;
    if (showProgress) {
      const pct = maxScroll > 0 ? Math.min(100, Math.max(0, Math.round((scrollTop / maxScroll) * 100))) : 0;
      const text = `${pct}%`;
      if (text !== state.lastProgressText) {
        state.lastProgressText = text;
        dom.docFooterProgress.textContent = text;
      }
    }
  }
}

function updateDocStats() {
  if (!state.hasNote) {
    dom.docMeta.textContent = "";
    updateScrollFooterPill();
    return;
  }
  const stats = state.mode === "source"
    ? countTextStats(sourceEditorInstance ? sourceEditorInstance.getMarkdown() : state.originalMarkdown)
    : richEditor.getTextStats();

  const parts = [];
  if (state.createdAt) parts.push(`创建于 ${formatTimestamp(state.createdAt)}`);
  if (state.updatedAt) parts.push(`更新于 ${formatTimestamp(state.updatedAt)}`);
  parts.push(`${stats.words.toLocaleString("en-US")} 字`);
  if (stats.readingMinutes > 0) parts.push(`约 ${stats.readingMinutes} 分钟阅读`);
  if (isLocalDoc() && state.filePath) {
    dom.docMeta.textContent = "";
    const pathEl = document.createElement("span");
    pathEl.className = "zw-doc-meta-path";
    pathEl.textContent = state.filePath;
    pathEl.title = `${state.filePath}（点击复制路径）`;
    pathEl.addEventListener("mouseenter", () => showPathTooltip(pathEl, state.filePath));
    pathEl.addEventListener("mouseleave", hidePathTooltip);
    pathEl.addEventListener("click", () => {
      copyTextFallback(state.filePath);
      showToast("已复制文件路径");
    });
    const statsEl = document.createElement("span");
    statsEl.textContent = parts.join("  ·  ");
    dom.docMeta.appendChild(pathEl);
    dom.docMeta.appendChild(statsEl);
  } else {
    dom.docMeta.textContent = parts.join("  ·  ");
  }

  dom.docFooterWords.textContent = `${stats.words.toLocaleString("en-US")} 字`;
  updateScrollFooterPill();
}

function scheduleStatsUpdate() {
  if (state.statsTimer) clearTimeout(state.statsTimer);
  const approxLen = state.mode === "source"
    ? (sourceEditorInstance ? sourceEditorInstance.getDocLength() : state.originalMarkdown.length)
    : (state.largeDocActive ? LAZY_DOC_BYTES : state.originalMarkdown.length);
  const delay = approxLen >= LAZY_DOC_BYTES ? 600 : 180;
  state.statsTimer = setTimeout(() => {
    state.statsTimer = null;
    if (state.isScrolling) {
      scheduleStatsUpdate();
      return;
    }
    updateDocStats();
  }, delay);
}

// =========================================================================
// Floating Minimap TOC (rail / pinned / hidden)
// =========================================================================
function cancelTocHoverTimer() {
  if (state.tocHoverTimer) {
    clearTimeout(state.tocHoverTimer);
    state.tocHoverTimer = null;
  }
}

function setTocHoverOpen(open) {
  cancelTocHoverTimer();
  state.tocHoverOpen = !!open;
  dom.app.setAttribute("data-toc-hover", state.tocHoverOpen ? "true" : "false");
  dom.toc.setAttribute("data-hover-open", state.tocHoverOpen ? "true" : "false");
  syncTocVisibility();
}

function scheduleTocHoverClose() {
  cancelTocHoverTimer();
  state.tocHoverTimer = setTimeout(() => {
    state.tocHoverTimer = null;
    if (state.tocMode === "rail") {
      state.tocHoverOpen = false;
      dom.app.setAttribute("data-toc-hover", "false");
      dom.toc.setAttribute("data-hover-open", "false");
      syncTocVisibility();
    }
  }, 240);
}

function syncTocVisibility() {
  const hasHeadings = state.hasNote && state.headings && state.headings.length > 0;
  dom.app.setAttribute("data-toc-mode", state.tocMode);
  dom.app.setAttribute("data-toc-hover", state.tocHoverOpen ? "true" : "false");
  dom.toc.setAttribute("data-toc-mode", state.tocMode);
  setIcon(dom.tocPin, state.tocMode === "pinned" ? "pinOff" : "pin", 13);
  dom.tocPin.title = state.tocMode === "pinned" ? "切换为悬浮目录" : "固定目录到右侧";
  dom.tocClose.title = state.tocMode === "pinned" ? "收起为悬浮目录" : "收起目录";

  dom.tocRail.hidden = !(hasHeadings && state.tocMode === "rail");
  const showCard = state.hasNote && (
    state.tocMode === "pinned" ||
    (state.tocMode === "rail" && state.tocHoverOpen && hasHeadings)
  );
  dom.toc.hidden = !showCard;
  dom.btnToc.setAttribute("data-active", state.tocMode === "pinned" ? "true" : "false");
}

function setTocMode(nextMode, persistToHost = true) {
  if (!["rail", "pinned", "hidden"].includes(nextMode)) return;
  state.tocMode = nextMode;
  writePref(STORAGE_KEYS.tocMode, nextMode);
  if (nextMode !== "rail") state.tocHoverOpen = false;
  dom.app.setAttribute("data-toc-hover", state.tocHoverOpen ? "true" : "false");
  dom.toc.setAttribute("data-hover-open", "false");
  renderTocRail();
  renderTocList();
  syncTocVisibility();
  if (persistToHost && state.docKind !== "scratchpad") {
    postHost({ type: "update_notes_pref", key: "toc_mode", value: nextMode });
  }
}

function jumpToHeadingItem(h, idx) {
  if (state.mode === "source") {
    getSourceEditor().jumpToByteOffset(h.byte_offset || 0);
  } else {
    richEditor.jumpToHeading(h.block_index, h.byte_offset);
  }
  setActiveTocItem(idx);
}

function renderTocRail() {
  dom.tocRail.innerHTML = "";
  state.tocRailIndices = [];
  if (!state.headings || state.headings.length === 0) {
    dom.tocRail.removeAttribute("data-dense");
    return;
  }
  const total = state.headings.length;
  dom.tocRail.setAttribute("data-dense", total > DENSE_TOC_THRESHOLD ? "true" : "false");
  const indices = [];
  if (total <= MAX_TOC_RAIL_TICKS) {
    for (let i = 0; i < total; i++) indices.push(i);
  } else {
    for (let s = 0; s < MAX_TOC_RAIL_TICKS; s++) {
      const idx = Math.round((s * (total - 1)) / (MAX_TOC_RAIL_TICKS - 1));
      if (indices.length === 0 || indices[indices.length - 1] !== idx) indices.push(idx);
    }
  }
  state.tocRailIndices = indices;
  const activeTickPos = findActiveTickPosition(state.activeTocIdx);
  indices.forEach((idx, tickPos) => {
    const h = state.headings[idx];
    const tick = document.createElement("button");
    tick.type = "button";
    tick.className = "zw-toc-tick";
    const lvl = Math.max(1, Math.min(4, h.level || 1));
    tick.setAttribute("data-level", String(lvl));
    tick.setAttribute("data-active", tickPos === activeTickPos ? "true" : "false");
    tick.setAttribute("aria-label", h.text || "");
    const prefix = state.headingNumbering && h.number && !hasLeadingHeadingNumber(h.text) ? `${h.number} ` : "";
    tick.title = prefix + (h.text || "");
    tick.addEventListener("click", (e) => {
      e.stopPropagation();
      jumpToHeadingItem(h, idx);
    });
    dom.tocRail.appendChild(tick);
  });
}

function findActiveTickPosition(activeIdx) {
  const indices = state.tocRailIndices;
  if (!indices || indices.length === 0) return -1;
  let lo = 0;
  let hi = indices.length - 1;
  let best = 0;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (indices[mid] <= activeIdx) {
      best = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return best;
}

function renderTocList() {
  dom.tocList.innerHTML = "";
  if (!state.headings || state.headings.length === 0) {
    const empty = document.createElement("div");
    empty.className = "zw-toc-empty";
    empty.textContent = "此文档没有标题";
    dom.tocList.appendChild(empty);
    return;
  }
  state.headings.forEach((h, idx) => {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-toc-item";
    btn.setAttribute("data-toc-idx", String(idx));
    btn.setAttribute("data-level", String(Math.max(1, Math.min(6, h.level || 1))));
    btn.setAttribute("data-active", idx === state.activeTocIdx ? "true" : "false");
    btn.style.paddingLeft = `${8 + Math.max(0, (h.level || 1) - 1) * 12}px`;
    const prefix = state.headingNumbering && h.number && !hasLeadingHeadingNumber(h.text) ? `${h.number}  ` : "";
    btn.textContent = prefix + (h.text || "");
    btn.addEventListener("click", () => jumpToHeadingItem(h, idx));
    dom.tocList.appendChild(btn);
  });
  updateTocScrollSpy();
}

function setActiveTocItem(activeIdx, force = false) {
  if (!force && activeIdx === state.activeTocIdx) return;
  const prevIdx = state.activeTocIdx;
  state.activeTocIdx = activeIdx;
  const listItems = dom.tocList.children;
  if (force) {
    for (let i = 0; i < listItems.length; i++) {
      listItems[i].setAttribute("data-active", i === activeIdx ? "true" : "false");
    }
  } else {
    if (listItems[prevIdx]) listItems[prevIdx].setAttribute("data-active", "false");
    if (listItems[activeIdx]) listItems[activeIdx].setAttribute("data-active", "true");
  }
  const ticks = dom.tocRail.children;
  const prevTick = findActiveTickPosition(prevIdx);
  const nextTick = findActiveTickPosition(activeIdx);
  if (force) {
    for (let i = 0; i < ticks.length; i++) {
      ticks[i].setAttribute("data-active", i === nextTick ? "true" : "false");
    }
  } else if (prevTick !== nextTick) {
    if (ticks[prevTick]) ticks[prevTick].setAttribute("data-active", "false");
    if (ticks[nextTick]) ticks[nextTick].setAttribute("data-active", "true");
  }
}

function revealActiveTocItemIfPinned() {
  if (state.tocMode !== "pinned" || state.tocHoverOpen || !dom.tocList) return;
  const activeEl = dom.tocList.children[state.activeTocIdx];
  if (activeEl && activeEl.scrollIntoView) {
    activeEl.scrollIntoView({ block: "nearest" });
  }
}

function updateTocScrollSpy() {
  if (state.tocMode === "hidden" || !state.headings.length) return;
  if (state.mode === "source") {
    if (!sourceEditorInstance) return;
    const topLine = sourceEditorInstance.getTopVisibleLine();
    const activeIdx = findActiveHeadingIndex(state.headings, (h) => h.block_index, topLine);
    setActiveTocItem(activeIdx);
    return;
  }
  const pm = dom.richRoot.querySelector(".ProseMirror");
  if (!pm) return;
  const children = pm.children;
  const thresholdY = dom.scroll.getBoundingClientRect().top + 68;
  const activeIdx = findActiveHeadingIndex(
    state.headings,
    (h) => {
      const el = children[h.block_index];
      return el ? el.getBoundingClientRect().top : NaN;
    },
    thresholdY
  );
  setActiveTocItem(activeIdx);
}

function updateTopbarState() {
  const isSource = state.mode === "source";
  if (dom.btnModeRich) {
    dom.btnModeRich.disabled = !state.hasNote;
    dom.btnModeRich.setAttribute("data-active", !isSource ? "true" : "false");
    dom.btnModeRich.setAttribute("aria-selected", !isSource ? "true" : "false");
  }
  if (dom.btnModeSource) {
    dom.btnModeSource.disabled = !state.hasNote;
    dom.btnModeSource.setAttribute("data-active", isSource ? "true" : "false");
    dom.btnModeSource.setAttribute("aria-selected", isSource ? "true" : "false");
  }
  if (dom.spModeRich) dom.spModeRich.setAttribute("data-active", !isSource ? "true" : "false");
  if (dom.spModeSource) dom.spModeSource.setAttribute("data-active", isSource ? "true" : "false");
  if (dom.btnImportLib) dom.btnImportLib.hidden = !isLocalDoc();
  dom.btnFind.disabled = !state.hasNote;
  dom.btnLock.disabled = !state.hasNote || !state.canLock;
  setIcon(dom.btnLock, state.readOnly ? "lock" : "unlock", 14);
  dom.btnLock.setAttribute("data-active", state.readOnly ? "true" : "false");
  dom.btnToc.disabled = !state.hasNote;
  if (dom.btnVersions) dom.btnVersions.disabled = !state.hasNote || state.docKind !== "note";
  dom.btnMore.disabled = !state.hasNote;
  dom.docTitle.readOnly = !state.hasNote || state.readOnly || isLocalDoc();
  dom.docTitle.title = isLocalDoc() && state.filePath ? state.filePath : "";
  updateSaveStatus(state.editSeq !== state.lastSyncedEditSeq ? "dirty" : "saved");
}

function updateBreadcrumb() {
  dom.breadcrumb.innerHTML = "";
  if (isLocalDoc() && state.filePath) {
    const iconEl = document.createElement("span");
    iconEl.className = "zw-breadcrumb-icon";
    iconEl.innerHTML = iconSvg("folder", 14);
    dom.breadcrumb.appendChild(iconEl);
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-breadcrumb-item zw-breadcrumb-path";
    btn.textContent = state.filePath;
    btn.title = state.filePath;
    btn.addEventListener("mouseenter", () => showPathTooltip(btn, state.filePath));
    btn.addEventListener("mouseleave", hidePathTooltip);
    btn.addEventListener("click", () => {
      hidePathTooltip();
      copyTextFallback(state.filePath);
      showToast("已复制文件路径");
    });
    dom.breadcrumb.appendChild(btn);
    return;
  }
  const ws = sidebar.getWorkspace();
  if (!state.hasNote || !state.noteKey || !ws.libraries) return;
  const [lid, nid] = state.noteKey.split(":");
  const lib = ws.libraries.find((l) => l.id === lid);
  if (!lib) return;
  const note = (lib.notes || []).find((n) => n.id === nid);

  const iconEl = document.createElement("span");
  iconEl.className = "zw-breadcrumb-icon";
  iconEl.innerHTML = iconSvg("folder", 14);
  dom.breadcrumb.appendChild(iconEl);

  const segments = [{ label: lib.name, libraryId: lib.id, folderId: null }];
  if (note && note.folder_id) {
    const byId = new Map((lib.folders || []).map((f) => [f.id, f]));
    const chain = [];
    let cur = note.folder_id;
    let guard = 0;
    while (cur && guard < 16) {
      const f = byId.get(cur);
      if (!f) break;
      chain.unshift({ label: f.name, libraryId: lib.id, folderId: f.id });
      cur = f.parent_id;
      guard += 1;
    }
    segments.push(...chain);
  }

  segments.forEach((seg, idx) => {
    if (idx > 0) {
      const sep = document.createElement("span");
      sep.className = "zw-breadcrumb-sep";
      sep.textContent = "›";
      dom.breadcrumb.appendChild(sep);
    }
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-breadcrumb-item";
    btn.textContent = seg.label;
    btn.title = seg.label;
    btn.addEventListener("click", () => {
      if (!state.sidebarOpen) setSidebarOpen(true, true);
      sidebar.revealFolder(seg.libraryId, seg.folderId);
    });
    dom.breadcrumb.appendChild(btn);
  });

  if (note) {
    const sep = document.createElement("span");
    sep.className = "zw-breadcrumb-sep";
    sep.textContent = "›";
    dom.breadcrumb.appendChild(sep);
    const curEl = document.createElement("span");
    curEl.className = "zw-breadcrumb-current";
    curEl.textContent = note.title || "无标题笔记";
    curEl.title = curEl.textContent;
    dom.breadcrumb.appendChild(curEl);
  }
}

function renderEmptyState(show, animate = false) {
  const prevHasNote = state.hasNote;
  const prevMode = state.mode;
  const shouldAnimate = show && animate && prevHasNote && state.hasCompletedFirstLoad && !state.sidebarOnly;
  const snapshot = shouldAnimate
    ? noteTransition.captureSnapshot({ mode: prevMode, hasNote: true })
    : null;

  if (show) {
    state.loadGeneration += 1;
    state.noteKey = "";
    state.libraryId = "";
    state.pendingSwitch = null;
  }
  state.hasNote = !show;
  dom.emptyState.hidden = !show;
  if (show) {
    dom.scroll.hidden = true;
    dom.sourceWrap.hidden = true;
    hideFloatingOverlays();
    dom.tocList.innerHTML = "";
    dom.tocRail.innerHTML = "";
    dom.docFooterPill.hidden = true;
    state.headings = [];
    if (!shouldAnimate) noteTransition.cancel();
  } else {
    dom.scroll.hidden = state.mode === "source";
    dom.sourceWrap.hidden = state.mode !== "source";
  }
  updateTopbarState();
  updateBreadcrumb();
  syncTocVisibility();
  if (shouldAnimate) {
    noteTransition.commit(snapshot, {
      mode: "rich",
      hasNote: false,
      direction: 1,
      animateBreadcrumb: false,
      animateTocRail: false,
      animateTocList: false
    });
  }
}

function serializeDocument() {
  if (!state.hasUserMutation) return state.originalMarkdown;
  return state.mode === "source" ? getSourceEditor().getMarkdown() : richEditor.getMarkdown();
}

function getInsertByteOffset() {
  return state.mode === "source"
    ? getSourceEditor().getInsertByteOffset()
    : richEditor.getInsertByteOffset();
}

function saveScrollPosition() {
  if (!state.noteKey) return;
  const scrollTop = state.mode === "source"
    ? (sourceEditorInstance ? sourceEditorInstance.getScrollTop() : 0)
    : dom.scroll.scrollTop;
  if (state.noteScrollCache.has(state.noteKey)) {
    state.noteScrollCache.delete(state.noteKey);
  }
  state.noteScrollCache.set(state.noteKey, scrollTop);
  while (state.noteScrollCache.size > MAX_LRU_NOTES) {
    const oldest = state.noteScrollCache.keys().next().value;
    state.noteScrollCache.delete(oldest);
  }
}

function emitOutlineNow(force = false) {
  if (state.outlineTimer) {
    clearTimeout(state.outlineTimer);
    state.outlineTimer = null;
  }
  const headings = state.mode === "source"
    ? extractOutlineFromMarkdown(sourceEditorInstance ? sourceEditorInstance.getMarkdown() : state.originalMarkdown)
    : richEditor.getOutline({ fast: richEditor.getBlockCount() > 300 });
  const sig = computeOutlineSignature(headings);
  if (!force && sig === state.lastOutlineSig && state.headings.length === headings.length) {
    return;
  }
  state.lastOutlineSig = sig;
  state.headings = headings;
  if (state.activeTocIdx >= headings.length) state.activeTocIdx = 0;
  renderTocRail();
  renderTocList();
  syncTocVisibility();
  postHost({
    type: "outline_changed",
    doc_session_id: state.docSessionId,
    headings
  });
}

function scheduleOutlineEmit() {
  if (state.outlineTimer) clearTimeout(state.outlineTimer);
  const delay = state.largeDocActive ? 200 : 80;
  state.outlineTimer = setTimeout(() => {
    state.outlineTimer = null;
    emitOutlineNow();
  }, delay);
}

function scheduleShadowSync() {
  if (state.composing) {
    state.pendingFlush = true;
    return;
  }
  if (state.syncTimer) clearTimeout(state.syncTimer);
  const approxLen = state.mode === "source"
    ? (sourceEditorInstance ? sourceEditorInstance.getDocLength() : state.originalMarkdown.length)
    : Math.max(state.originalMarkdown.length, state.largeDocActive ? LAZY_DOC_BYTES : 0);
  const delay = state.docKind === "scratchpad"
    ? 250
    : approxLen <= 32768
      ? 50
      : approxLen <= 131072
        ? 220
        : approxLen <= 262144
          ? 450
          : 750;
  state.syncTimer = setTimeout(() => {
    state.syncTimer = null;
    flushShadowDraftNow();
  }, delay);
}

function markDocumentDirty(meta) {
  state.hasUserMutation = true;
  state.editSeq += 1;
  if (!state.dirtyNotified) {
    state.dirtyNotified = true;
    postHost({ type: "dirty_state", dirty: true });
  }
  updateSaveStatus("dirty");
  if (state.mode === "source" || !meta || meta.headingsMaybeChanged !== false) {
    scheduleOutlineEmit();
  }
  scheduleStatsUpdate();
  scheduleShadowSync();
}

function flushPendingTitleNow(skipPost = false) {
  if (!state.titleTimer) return null;
  clearTimeout(state.titleTimer);
  state.titleTimer = null;
  if (state.readOnly || !state.hasNote) return null;
  const title = (dom.docTitle.value || "").replace(/\r?\n/g, " ").trim() || "无标题笔记";
  const payload = {
    type: "title_changed",
    doc_session_id: state.docSessionId,
    title
  };
  if (!skipPost) {
    postHost(payload);
    if (state.dirtyNotified && (!state.hasUserMutation || state.editSeq === state.lastSyncedEditSeq)) {
      state.dirtyNotified = false;
      updateSaveStatus("saved");
      postHost({ type: "dirty_state", dirty: false });
    }
  }
  return payload;
}

function flushShadowDraftNow() {
  const flushedTitle = flushPendingTitleNow();
  if (state.syncTimer) {
    clearTimeout(state.syncTimer);
    state.syncTimer = null;
  }
  if (!state.hasUserMutation || state.editSeq === state.lastSyncedEditSeq) {
    if (flushedTitle && state.dirtyNotified) {
      state.dirtyNotified = false;
      updateSaveStatus("saved");
      postHost({ type: "dirty_state", dirty: false });
    }
    return;
  }
  if (state.composing) {
    state.pendingFlush = true;
    return;
  }
  state.pendingFlush = false;
  const md = serializeDocument();
  state.lastSyncedEditSeq = state.editSeq;
  state.dirtyNotified = false;
  saveScrollPosition();
  updateSaveStatus("saved");
  postHost({
    type: "doc_mutated",
    doc_session_id: state.docSessionId,
    markdown: md,
    edit_seq: state.editSeq,
    insert_byte: getInsertByteOffset()
  });
}

// =========================================================================
// Find Bar
// =========================================================================
function runCurrentFind(action) {
  const q = dom.findInput.value || "";
  if (state.mode === "source") getSourceEditor().runFind(q, state.findCaseSensitive, action);
  else richEditor.runFind(q, state.findCaseSensitive, action);
}

function openFindBar() {
  if (!state.hasNote) return;
  state.findOpen = true;
  dom.findBar.hidden = false;
  dom.btnFind.setAttribute("data-active", "true");
  dom.findInput.focus();
  dom.findInput.select();
  if (dom.findInput.value) runCurrentFind("update");
}

function closeFindBar() {
  state.findOpen = false;
  dom.findBar.hidden = true;
  dom.btnFind.setAttribute("data-active", "false");
  if (state.mode === "source") {
    if (sourceEditorInstance) sourceEditorInstance.runFind("", false, "clear");
  } else {
    richEditor.runFind("", false, "clear");
  }
  dom.findCount.textContent = "0/0";
}

// =========================================================================
// Dropdown Menu & Popover Helpers
// =========================================================================
function closeDropdownMenu() {
  state.dropdownOpen = false;
  state.dropdownAnchor = null;
  dom.dropdownMenu.hidden = true;
}

function openDropdownMenu(anchorOrPoint, items) {
  hidePathTooltip();
  dom.dropdownMenu.innerHTML = "";
  items.forEach((item) => {
    if (item.sep) {
      const sep = document.createElement("div");
      sep.className = "zw-block-menu-sep";
      dom.dropdownMenu.appendChild(sep);
      return;
    }
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-block-menu-item" + (item.danger ? " zw-block-menu-danger" : "");
    if (item.active) btn.setAttribute("data-active", "true");

    const main = document.createElement("span");
    main.className = "zw-menu-item-main";
    if (item.icon) {
      const ic = document.createElement("span");
      ic.className = "zw-menu-icon";
      ic.innerHTML = iconSvg(item.icon, 14);
      main.appendChild(ic);
    }
    const labelSpan = document.createElement("span");
    labelSpan.textContent = item.label;
    main.appendChild(labelSpan);
    btn.appendChild(main);

    if (item.hint) {
      const hintSpan = document.createElement("span");
      hintSpan.className = "zw-slash-hint";
      hintSpan.textContent = item.hint;
      btn.appendChild(hintSpan);
    } else if (item.active) {
      const chk = document.createElement("span");
      chk.className = "zw-menu-icon";
      chk.innerHTML = iconSvg("check", 13);
      btn.appendChild(chk);
    }

    btn.addEventListener("mousedown", (e) => {
      e.preventDefault();
      e.stopPropagation();
      closeDropdownMenu();
      item.onSelect();
    });
    dom.dropdownMenu.appendChild(btn);
  });

  const isPoint = anchorOrPoint && typeof anchorOrPoint.x === "number" && typeof anchorOrPoint.y === "number";
  const rect = isPoint
    ? { left: anchorOrPoint.x, right: anchorOrPoint.x, top: anchorOrPoint.y, bottom: anchorOrPoint.y }
    : anchorOrPoint.getBoundingClientRect();
  dom.dropdownMenu.hidden = false;
  const w = dom.dropdownMenu.offsetWidth || 208;
  const h = dom.dropdownMenu.offsetHeight || 220;
  let left = Math.max(8, Math.min(window.innerWidth - w - 8, rect.left));
  if (!isPoint && rect.right > window.innerWidth - 180) {
    left = Math.max(8, Math.min(window.innerWidth - w - 8, rect.right - w));
  }
  let top = isPoint ? rect.top : rect.bottom + 4;
  if (top + h > window.innerHeight - 8) {
    top = Math.max(8, rect.top - h - (isPoint ? 0 : 4));
  }
  dom.dropdownMenu.style.left = Math.round(left) + "px";
  dom.dropdownMenu.style.top = Math.round(top) + "px";
  state.dropdownOpen = true;
  state.dropdownAnchor = isPoint ? null : anchorOrPoint;
}

function openImportLibraryMenu(anchorOrPoint, noteId = null) {
  const libs = state.externalLibraries || [];
  if (libs.length <= 1) {
    flushShadowDraftNow();
    postHost({
      type: "import_external_to_library",
      library_id: libs[0]?.id || null,
      note_id: noteId || null
    });
    return;
  }
  openDropdownMenu(anchorOrPoint, libs.map((lib) => ({
    label: `收录到「${lib.name}」`,
    icon: "folder",
    onSelect: () => {
      flushShadowDraftNow();
      postHost({
        type: "import_external_to_library",
        library_id: lib.id,
        note_id: noteId || null
      });
    }
  })));
}

function openPopoverAt(title, anchorRect, buildBody, onApply, applyLabel = "应用") {
  dom.popoverTitle.textContent = title;
  dom.popoverApply.textContent = applyLabel;
  dom.popoverBody.innerHTML = "";
  buildBody(dom.popoverBody);
  state.popoverAction = onApply;
  dom.popover.hidden = false;
  const w = dom.popover.offsetWidth || Math.min(340, Math.max(180, window.innerWidth - 16));
  const h = dom.popover.offsetHeight || 160;
  const rect = anchorRect && typeof anchorRect.getBoundingClientRect === "function"
    ? anchorRect.getBoundingClientRect()
    : anchorRect;
  const hasValidRect = Boolean(
    rect &&
    Number.isFinite(rect.left) &&
    Number.isFinite(rect.top) &&
    !(rect.left === 0 && rect.top === 0 && (rect.width || 0) === 0 && (rect.height || 0) === 0)
  );
  const anchorBottom = hasValidRect && Number.isFinite(rect.bottom) ? rect.bottom : rect?.top;
  const baseLeft = hasValidRect ? rect.left : window.innerWidth / 2 - w / 2;
  const baseTop = hasValidRect ? anchorBottom + 8 : window.innerHeight / 3;
  dom.popover.style.left = Math.round(Math.max(8, Math.min(window.innerWidth - w - 8, baseLeft))) + "px";
  dom.popover.style.top = Math.round(Math.max(8, Math.min(window.innerHeight - h - 8, baseTop))) + "px";
}

function closePopover() {
  dom.popover.hidden = true;
  state.popoverAction = null;
}

function openTextPromptPopover(title, placeholder, initialValue, onSubmit) {
  let inputEl;
  openPopoverAt(title, null, (body) => {
    inputEl = document.createElement("input");
    inputEl.type = "text";
    inputEl.className = "zw-field-input";
    inputEl.placeholder = placeholder;
    inputEl.value = initialValue || "";
    inputEl.addEventListener("keydown", (ev) => {
      if (ev.key === "Enter") {
        ev.preventDefault();
        if (state.popoverAction) state.popoverAction();
      } else if (ev.key === "Escape") {
        ev.preventDefault();
        closePopover();
      }
    });
    body.appendChild(inputEl);
    setTimeout(() => {
      inputEl.focus();
      inputEl.select();
    }, 10);
  }, () => {
    const val = (inputEl.value || "").trim();
    closePopover();
    if (val) onSubmit(val);
  }, "确定");
}

function openConfirmPopover(title, message, onConfirm) {
  openPopoverAt(title, null, (body) => {
    const p = document.createElement("div");
    p.style.fontSize = "12.5px";
    p.style.color = "var(--zw-fg-muted)";
    p.textContent = message;
    body.appendChild(p);
  }, () => {
    closePopover();
    onConfirm();
  }, "确认删除");
}

function openMathPopover(opts) {
  let inputEl;
  openPopoverAt(opts.displayMode ? "编辑数学公式块 (LaTeX)" : "编辑行内公式 (LaTeX)", opts.anchorRect, (body) => {
    inputEl = document.createElement("input");
    inputEl.type = "text";
    inputEl.className = "zw-field-input";
    inputEl.value = opts.initialTex || "";
    inputEl.placeholder = "例如：\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}";

    const preview = document.createElement("div");
    preview.className = "zw-math-preview";
    const renderMathPreview = () => {
      try {
        preview.innerHTML = texToMathML(inputEl.value, opts.displayMode);
      } catch (_) {
        preview.textContent = inputEl.value;
      }
    };
    renderMathPreview();

    inputEl.addEventListener("input", renderMathPreview);
    inputEl.addEventListener("keydown", (ev) => {
      if (ev.key === "Enter") {
        ev.preventDefault();
        if (state.popoverAction) state.popoverAction();
      } else if (ev.key === "Escape") {
        ev.preventDefault();
        closePopover();
      }
    });

    body.appendChild(inputEl);
    body.appendChild(preview);
    setTimeout(() => {
      inputEl.focus();
      inputEl.select();
    }, 10);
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
// Dual Left-Gutter Handle (+ & ⋮⋮), Slash Menu, Bubble & Table Bars
// =========================================================================
function hideFloatingOverlays() {
  dom.bubbleBar.hidden = true;
  dom.tableBar.hidden = true;
  closeSlashMenu();
  closeBlockMenu();
  closeDropdownMenu();
  hideBlockGutter();
  hidePathTooltip();
  closePopover();
}

function getPmTopLevelElements() {
  const pm = dom.richRoot.querySelector(".ProseMirror");
  if (!pm) return [];
  return Array.from(pm.children);
}

function hideBlockGutter() {
  if (state.blockHandle.dragging || state.blockHandle.menuOpen) return;
  state.blockHandle.hoveredIndex = -1;
  dom.blockGutter.hidden = true;
}

function closeBlockMenu() {
  state.blockHandle.menuOpen = false;
  state.blockHandle.menuIndex = -1;
  dom.blockMenu.hidden = true;
}

function positionBlockGutterForIndex(idx) {
  if (state.mode !== "rich" || state.readOnly || !state.hasNote || state.docKind === "scratchpad") {
    hideBlockGutter();
    return;
  }
  const children = getPmTopLevelElements();
  if (idx < 0 || idx >= children.length) {
    hideBlockGutter();
    return;
  }
  const el = children[idx];
  const rect = el.getBoundingClientRect();
  const scrollRect = dom.scroll.getBoundingClientRect();
  if (rect.bottom < scrollRect.top + 4 || rect.top > scrollRect.bottom - 4) {
    dom.blockGutter.hidden = true;
    return;
  }
  const left = Math.max(scrollRect.left + 4, rect.left - 50);
  const top = Math.max(scrollRect.top + 2, Math.min(scrollRect.bottom - 26, rect.top + 3));
  state.blockHandle.hoveredIndex = idx;
  dom.blockGutter.style.left = Math.round(left) + "px";
  dom.blockGutter.style.top = Math.round(top) + "px";
  dom.blockGutter.hidden = false;
}

function makeMenuBtn(label, iconName, opts = {}) {
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "zw-block-menu-item" + (opts.danger ? " zw-block-menu-danger" : "");
  if (opts.active) btn.setAttribute("data-active", "true");
  const main = document.createElement("span");
  main.className = "zw-menu-item-main";
  if (iconName) {
    const ic = document.createElement("span");
    ic.className = "zw-menu-icon";
    ic.innerHTML = iconSvg(iconName, 14);
    main.appendChild(ic);
  }
  const txt = document.createElement("span");
  txt.textContent = label;
  main.appendChild(txt);
  btn.appendChild(main);
  if (opts.hint) {
    const hintSpan = document.createElement("span");
    hintSpan.className = "zw-slash-hint";
    hintSpan.textContent = opts.hint;
    btn.appendChild(hintSpan);
  }
  btn.addEventListener("mousedown", (e) => {
    e.preventDefault();
    e.stopPropagation();
    opts.onClick();
  });
  return btn;
}

function openBlockMenu(blockIndex) {
  if (state.mode !== "rich" || state.readOnly) return;
  const activeKind = richEditor.getTopLevelBlockType(blockIndex);
  dom.blockMenu.innerHTML = "";

  if (activeKind === "callout") {
    const swatchTitle = document.createElement("div");
    swatchTitle.className = "zw-block-menu-title";
    swatchTitle.textContent = "高亮配色";
    dom.blockMenu.appendChild(swatchTitle);

    const swatchRow = document.createElement("div");
    swatchRow.className = "zw-menu-swatch-row";
    CALLOUT_SWATCHES.forEach((sw) => {
      const dot = document.createElement("button");
      dot.type = "button";
      dot.className = "zw-callout-dot";
      dot.setAttribute("data-variant", sw.id);
      dot.title = sw.label;
      dot.innerHTML = iconSvg(`callout${sw.id[0].toUpperCase()}${sw.id.slice(1)}`, 13);
      dot.addEventListener("mousedown", (e) => {
        e.preventDefault();
        e.stopPropagation();
        closeBlockMenu();
        richEditor.setCalloutVariant(blockIndex, sw.id);
      });
      swatchRow.appendChild(dot);
    });
    dom.blockMenu.appendChild(swatchRow);

    const sep0 = document.createElement("div");
    sep0.className = "zw-block-menu-sep";
    dom.blockMenu.appendChild(sep0);
  }

  if (activeKind === "image_row") {
    dom.blockMenu.appendChild(
      makeMenuBtn("拆分为单行图片", "splitRows", {
        onClick: () => {
          closeBlockMenu();
          richEditor.splitImageRow(blockIndex);
        }
      })
    );
    dom.blockMenu.appendChild(
      makeMenuBtn("交换左右图片", "swap", {
        onClick: () => {
          closeBlockMenu();
          richEditor.swapImageRow(blockIndex);
        }
      })
    );
    const sepImg = document.createElement("div");
    sepImg.className = "zw-block-menu-sep";
    dom.blockMenu.appendChild(sepImg);
  }

  const title = document.createElement("div");
  title.className = "zw-block-menu-title";
  title.textContent = "转换为";
  dom.blockMenu.appendChild(title);

  BLOCK_TURN_ITEMS.forEach((item) => {
    dom.blockMenu.appendChild(
      makeMenuBtn(item.label, item.icon, {
        active: activeKind === item.kind,
        hint: item.hint,
        onClick: () => {
          closeBlockMenu();
          richEditor.turnBlockInto(item.kind, blockIndex);
          positionBlockGutterForIndex(blockIndex);
        }
      })
    );
  });

  const sep = document.createElement("div");
  sep.className = "zw-block-menu-sep";
  dom.blockMenu.appendChild(sep);

  dom.blockMenu.appendChild(
    makeMenuBtn("在上方插入块", "insertAbove", {
      onClick: () => {
        closeBlockMenu();
        const rect = richEditor.insertEmptyBlockNear(blockIndex, true);
        openSlashMenuFromPlus(rect);
      }
    })
  );
  dom.blockMenu.appendChild(
    makeMenuBtn("在下方插入块", "insertBelow", {
      onClick: () => {
        closeBlockMenu();
        const rect = richEditor.insertEmptyBlockNear(blockIndex, false);
        openSlashMenuFromPlus(rect);
      }
    })
  );
  dom.blockMenu.appendChild(
    makeMenuBtn("复制当前块", "duplicate", {
      onClick: () => {
        closeBlockMenu();
        richEditor.duplicateBlock(blockIndex);
      }
    })
  );
  dom.blockMenu.appendChild(
    makeMenuBtn("复制为 Markdown", "copy", {
      onClick: () => {
        closeBlockMenu();
        copyTextFallback(richEditor.getTopLevelBlockMarkdown(blockIndex));
        showToast("已复制块 Markdown");
      }
    })
  );
  dom.blockMenu.appendChild(
    makeMenuBtn("删除块", "trash", {
      danger: true,
      onClick: () => {
        closeBlockMenu();
        hideBlockGutter();
        richEditor.deleteBlock(blockIndex);
      }
    })
  );

  const hRect = dom.blockHandle.getBoundingClientRect();
  dom.blockMenu.hidden = false;
  dom.blockMenu.scrollTop = 0;
  state.blockHandle.menuOpen = true;
  state.blockHandle.menuIndex = blockIndex;
  const mw = dom.blockMenu.offsetWidth || 216;
  const mh = dom.blockMenu.offsetHeight || 340;
  let left = hRect.right + 6;
  if (left + mw > window.innerWidth - 8) left = Math.max(8, hRect.left - mw - 6);
  let top = hRect.top;
  if (top + mh > window.innerHeight - 8) top = Math.max(8, window.innerHeight - mh - 8);
  dom.blockMenu.style.left = Math.round(left) + "px";
  dom.blockMenu.style.top = Math.round(top) + "px";
}

function positionFixedAbove(el, rect, gap = 8) {
  el.hidden = false;
  const w = el.offsetWidth || 280;
  const h = el.offsetHeight || 38;
  let left = rect.left + ((rect.right || rect.left) - rect.left) / 2 - w / 2;
  left = Math.max(8, Math.min(window.innerWidth - w - 8, left));
  let top = rect.top - h - gap;
  if (top < 8) top = (rect.bottom || rect.top + 20) + gap;
  top = Math.max(8, Math.min(window.innerHeight - h - 8, top));
  el.style.left = Math.round(left) + "px";
  el.style.top = Math.round(top) + "px";
}

function filterSlashItems(query) {
  const q = String(query || "").trim().toLowerCase();
  if (!q) return SLASH_ITEMS;
  return SLASH_ITEMS.filter(
    (it) =>
      it.id.includes(q) ||
      it.label.toLowerCase().includes(q) ||
      (it.keywords && it.keywords.includes(q))
  );
}

function openSlashMenuFromPlus(rect) {
  state.slash.open = true;
  state.slash.fromPlus = true;
  state.slash.filter = "";
  state.slash.selectedIndex = 0;
  state.slash.anchorRect = rect;
  renderSlashMenu(SLASH_ITEMS, rect, true);
}

function updateFloatingBars() {
  if (state.mode !== "rich" || state.readOnly || !state.hasNote) {
    dom.bubbleBar.hidden = true;
    dom.tableBar.hidden = true;
    if (!state.slash.fromPlus) closeSlashMenu();
    return;
  }

  const slashCtx = richEditor.getSlashContext();
  if (slashCtx) {
    const items = filterSlashItems(slashCtx.filter);
    if (items.length > 0) {
      const freshOpen = !state.slash.open || state.slash.filter !== slashCtx.filter || state.slash.fromPlus;
      if (freshOpen) state.slash.selectedIndex = 0;
      state.slash.open = true;
      state.slash.fromPlus = false;
      state.slash.filter = slashCtx.filter;
      state.slash.anchorRect = slashCtx.rect;
      renderSlashMenu(items, slashCtx.rect, freshOpen);
    } else {
      closeSlashMenu();
    }
  } else if (!state.slash.fromPlus) {
    closeSlashMenu();
  }

  const bubbleRect = richEditor.getSelectionBubbleRect();
  if (bubbleRect && !state.slash.open) {
    const kind = richEditor.getCurrentBlockKind();
    const meta = BLOCK_TURN_ITEMS.find((it) => it.kind === kind) || BLOCK_TURN_ITEMS[0];
    dom.bubbleTurn.textContent = `${meta.short || meta.label} ▾`;
    positionFixedAbove(dom.bubbleBar, bubbleRect, 8);
    dom.bubbleBar.querySelectorAll("button[data-cmd]").forEach((btn) => {
      const cmd = btn.getAttribute("data-cmd");
      const active =
        (cmd === "bold" && richEditor.isMarkActive("strong")) ||
        (cmd === "italic" && richEditor.isMarkActive("em")) ||
        (cmd === "strike" && richEditor.isMarkActive("strike")) ||
        (cmd === "inline_code" && richEditor.isMarkActive("code")) ||
        (cmd === "highlight" && richEditor.isMarkActive("highlight")) ||
        (cmd === "link" && richEditor.isMarkActive("link"));
      btn.setAttribute("data-active", active ? "true" : "false");
    });
  } else {
    dom.bubbleBar.hidden = true;
  }

  const tableRect = richEditor.getTableAnchorRect();
  if (tableRect && !state.slash.open) {
    const activeAlign = richEditor.getTableColumnAlign ? richEditor.getTableColumnAlign() : null;
    dom.tableBar.querySelectorAll("button[data-tcmd]").forEach((btn) => {
      const tcmd = btn.getAttribute("data-tcmd");
      const active =
        (tcmd === "align_left" && activeAlign === "left") ||
        (tcmd === "align_center" && activeAlign === "center") ||
        (tcmd === "align_right" && activeAlign === "right");
      btn.setAttribute("data-active", active ? "true" : "false");
    });
    positionFixedAbove(dom.tableBar, tableRect, 6);
  } else {
    dom.tableBar.hidden = true;
  }
}

function renderSlashMenu(items, rect, resetScroll = false) {
  dom.slashMenu.innerHTML = "";
  let selectedBtn = null;
  let lastGroup = "";
  items.forEach((item, idx) => {
    if (item.group && item.group !== lastGroup) {
      lastGroup = item.group;
      const g = document.createElement("div");
      g.className = "zw-slash-group";
      g.textContent = item.group;
      dom.slashMenu.appendChild(g);
    }
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-slash-item";
    const isSel = idx === state.slash.selectedIndex;
    btn.setAttribute("data-selected", isSel ? "true" : "false");
    if (isSel) selectedBtn = btn;

    const main = document.createElement("span");
    main.className = "zw-slash-item-main";
    const ic = document.createElement("span");
    ic.className = "zw-slash-icon";
    ic.innerHTML = iconSvg(item.icon || "paragraph", 14);
    const labelSpan = document.createElement("span");
    labelSpan.textContent = item.label;
    main.appendChild(ic);
    main.appendChild(labelSpan);

    const hintSpan = document.createElement("span");
    hintSpan.className = "zw-slash-hint";
    hintSpan.textContent = item.hint;
    btn.appendChild(main);
    btn.appendChild(hintSpan);
    btn.addEventListener("mousedown", (e) => {
      e.preventDefault();
      executeSlashItem(item);
    });
    dom.slashMenu.appendChild(btn);
  });
  dom.slashMenu.hidden = false;
  if (rect) {
    const left = Math.max(8, Math.min(window.innerWidth - 260, rect.left));
    let top = (rect.bottom || rect.top + 20) + 6;
    const estH = Math.min(340, dom.slashMenu.offsetHeight || 280);
    if (top + estH > window.innerHeight - 8) {
      top = Math.max(8, rect.top - estH - 6);
    }
    dom.slashMenu.style.left = Math.round(left) + "px";
    dom.slashMenu.style.top = Math.round(top) + "px";
  }
  if (resetScroll) {
    dom.slashMenu.scrollTop = 0;
  } else if (selectedBtn && selectedBtn.scrollIntoView) {
    selectedBtn.scrollIntoView({ block: "nearest" });
  }
}

function closeSlashMenu() {
  state.slash.open = false;
  state.slash.fromPlus = false;
  state.slash.filter = "";
  state.slash.selectedIndex = 0;
  state.slash.anchorRect = null;
  dom.slashMenu.hidden = true;
}

function executeSlashItem(item) {
  closeSlashMenu();
  richEditor.replaceSlashTrigger(item);
}

// =========================================================================
// Instantiate Sidebar, Rich Editor (ProseMirror), Source Editor (CM6)
// =========================================================================
const sidebar = createSidebar(
  {
    searchToggleBtn: dom.sidebarSearchBtn,
    addLibBtn: dom.addLibBtn,
    searchWrap: dom.sidebarSearchWrap,
    searchInput: dom.sidebarSearchInput,
    searchResults: dom.searchResults,
    tree: dom.tree
  },
  {
    onSelectNote: (library_id, note_id) => {
      const nextKey = `${library_id}:${note_id}`;
      if (!state.sidebarOnly && state.hasNote && state.noteKey === nextKey && state.canLock) {
        if (state.sidebarOverlay) setSidebarOpen(false, false);
        return;
      }
      if (state.sidebarOnly) {
        if (sidebar.getWorkspace().active_note_key !== nextKey) {
          sidebar.setActiveNoteKey(nextKey);
        }
      } else {
        if (state.noteKey !== nextKey) {
          state.pendingSwitch = {
            fromKey: state.noteKey,
            toKey: nextKey,
            direction: sidebar.getNoteDirection(state.noteKey, nextKey),
            at: performance.now()
          };
          sidebar.setActiveNoteKey(nextKey);
        }
        flushShadowDraftNow();
      }
      if (state.sidebarOverlay) setSidebarOpen(false, false);
      postHost({ type: "select_note", library_id, note_id });
    },
    onCreateLibrary: () => {
      openTextPromptPopover("新建笔记库", "输入笔记库名称", "", (name) => {
        postHost({ type: "create_library", name });
      });
    },
    onCreateFolder: (library_id, parent_id) => {
      openTextPromptPopover("新建目录", "输入目录名称", "", (name) => {
        postHost({ type: "create_folder", library_id, parent_id, name });
      });
    },
    onCreateNote: (library_id, folder_id) => {
      if (!state.sidebarOnly) flushShadowDraftNow();
      if (state.sidebarOverlay) setSidebarOpen(false, false);
      postHost({ type: "create_note", library_id, folder_id, title: "无标题笔记" });
    },
    onMoveNote: (library_id, note_id, folder_id) => {
      postHost({ type: "move_note", library_id, note_id, folder_id });
    },
    onMoveFolder: (library_id, folder_id, parent_id) => {
      postHost({ type: "move_folder", library_id, folder_id, parent_id });
    },
    onSearch: (query) => {
      postHost({ type: "search_notes", query });
    },
    onOpenSearchHit: (library_id, note_id, start_byte, end_byte, query) => {
      const nextKey = `${library_id}:${note_id}`;
      if (state.sidebarOnly) {
        if (sidebar.getWorkspace().active_note_key !== nextKey) {
          sidebar.setActiveNoteKey(nextKey);
        }
      } else {
        if (state.noteKey !== nextKey) {
          state.pendingSwitch = {
            fromKey: state.noteKey,
            toKey: nextKey,
            direction: sidebar.getNoteDirection(state.noteKey, nextKey),
            at: performance.now()
          };
          sidebar.setActiveNoteKey(nextKey);
        }
        flushShadowDraftNow();
      }
      if (state.sidebarOverlay) setSidebarOpen(false, false);
      postHost({ type: "open_search_hit", library_id, note_id, start_byte, end_byte, query });
    },
    onShowPathTooltip: (anchor, text) => showPathTooltip(anchor, text),
    onHidePathTooltip: () => hidePathTooltip(),
    onOpenTreeMenu: (anchor, info) => {
      if (info.kind === "local_library") {
        openDropdownMenu(anchor, [
          {
            label: "允许 AI 读取",
            icon: "rich",
            active: !!info.ai_readable,
            onSelect: () => {
              const nextRead = !info.ai_readable;
              postHost({
                type: "set_library_ai_permission",
                library_id: info.library_id,
                ai_readable: nextRead,
                ai_writable: nextRead ? !!info.ai_writable : false
              });
            }
          },
          {
            label: "允许 AI 修改本地文件",
            icon: "code",
            active: !!info.ai_writable,
            onSelect: () => {
              const nextWrite = !info.ai_writable;
              postHost({
                type: "set_library_ai_permission",
                library_id: info.library_id,
                ai_readable: nextWrite ? true : !!info.ai_readable,
                ai_writable: nextWrite
              });
            }
          },
          { sep: true },
          {
            label: "清空「本地目录」",
            icon: "trash",
            danger: true,
            onSelect: () => {
              if (!info.note_count) return;
              openConfirmPopover("清空「本地目录」", "仅移除列表记录，不会删除磁盘上的原始 Markdown 文件。确定继续吗？", () => {
                postHost({ type: "clear_local_files" });
              });
            }
          }
        ]);
      } else if (info.kind === "library") {
        openDropdownMenu(anchor, [
          {
            label: "新建根目录",
            icon: "folderPlus",
            onSelect: () => openTextPromptPopover("新建目录", "输入目录名称", "", (name) => {
              postHost({ type: "create_folder", library_id: info.library_id, parent_id: null, name });
            })
          },
          {
            label: "新建笔记",
            icon: "plus",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "create_note", library_id: info.library_id, folder_id: null, title: "无标题笔记" });
            }
          },
          { sep: true },
          {
            label: "允许 AI 读取",
            icon: "rich",
            active: !!info.ai_readable,
            onSelect: () => {
              const nextRead = !info.ai_readable;
              postHost({
                type: "set_library_ai_permission",
                library_id: info.library_id,
                ai_readable: nextRead,
                ai_writable: nextRead ? !!info.ai_writable : false
              });
            }
          },
          {
            label: "允许 AI 创建和更新",
            icon: "code",
            active: !!info.ai_writable,
            onSelect: () => {
              const nextWrite = !info.ai_writable;
              postHost({
                type: "set_library_ai_permission",
                library_id: info.library_id,
                ai_readable: nextWrite ? true : !!info.ai_readable,
                ai_writable: nextWrite
              });
            }
          },
          { sep: true },
          {
            label: "重命名笔记库",
            onSelect: () => openTextPromptPopover("重命名笔记库", "输入新名称", info.name, (name) => {
              postHost({ type: "rename_library", library_id: info.library_id, name });
            })
          },
          {
            label: "删除笔记库",
            icon: "trash",
            danger: true,
            onSelect: () => openConfirmPopover("删除笔记库", `确定删除「${info.name}」吗？`, () => {
              postHost({ type: "delete_library", library_id: info.library_id });
            })
          }
        ]);
      } else if (info.kind === "folder") {
        const items = [];
        if (info.depth < info.max_depth) {
          items.push({
            label: "新建子目录",
            icon: "folderPlus",
            onSelect: () => openTextPromptPopover("新建子目录", "输入目录名称", "", (name) => {
              postHost({ type: "create_folder", library_id: info.library_id, parent_id: info.folder_id, name });
            })
          });
        }
        items.push(
          {
            label: "新建笔记",
            icon: "plus",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "create_note", library_id: info.library_id, folder_id: info.folder_id, title: "无标题笔记" });
            }
          },
          { sep: true },
          {
            label: "重命名目录",
            onSelect: () => openTextPromptPopover("重命名目录", "输入新名称", info.name, (name) => {
              postHost({ type: "rename_folder", library_id: info.library_id, folder_id: info.folder_id, name });
            })
          },
          {
            label: "删除目录",
            icon: "trash",
            danger: true,
            onSelect: () => openConfirmPopover("删除目录", `确定删除「${info.name}」及其子项吗？`, () => {
              postHost({ type: "delete_folder", library_id: info.library_id, folder_id: info.folder_id });
            })
          }
        );
        openDropdownMenu(anchor, items);
      } else if (info.kind === "local_note") {
        openDropdownMenu(anchor, [
          {
            label: "复制文件路径",
            icon: "copy",
            onSelect: () => {
              if (info.file_path) {
                copyTextFallback(info.file_path);
                showToast("已复制文件路径");
              }
            }
          },
          {
            label: "复制文件内容 (Markdown)",
            icon: "markdown",
            onSelect: () => {
              postHost({
                type: "copy_note_content",
                library_id: info.library_id,
                note_id: info.note_id
              });
            }
          },
          {
            label: "复制笔记引用",
            icon: "link",
            onSelect: () => {
              postHost({
                type: "copy_note_reference",
                library_id: info.library_id,
                note_id: info.note_id
              });
            }
          },
          {
            label: "在访达中显示",
            icon: "folder",
            onSelect: () => postHost({ type: "reveal_local_file", note_id: info.note_id })
          },
          { sep: true },
          {
            label: "收录到笔记库…",
            icon: "library",
            onSelect: () => openImportLibraryMenu(anchor, info.note_id)
          },
          {
            label: "导出为 Markdown (.md)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "markdown", library_id: info.library_id, note_id: info.note_id });
            }
          },
          {
            label: "导出为 HTML (.html)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "html", library_id: info.library_id, note_id: info.note_id });
            }
          },
          {
            label: "导出为 PDF (.pdf)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "pdf", library_id: info.library_id, note_id: info.note_id });
            }
          },
          { sep: true },
          {
            label: "从「本地目录」移除",
            icon: "trash",
            danger: true,
            onSelect: () => postHost({ type: "remove_local_file", note_id: info.note_id })
          }
        ]);
      } else if (info.kind === "note") {
        openDropdownMenu(anchor, [
          {
            label: "复制文件内容 (Markdown)",
            icon: "copy",
            onSelect: () => {
              postHost({
                type: "copy_note_content",
                library_id: info.library_id,
                note_id: info.note_id
              });
            }
          },
          {
            label: "复制笔记引用",
            icon: "link",
            onSelect: () => {
              postHost({
                type: "copy_note_reference",
                library_id: info.library_id,
                note_id: info.note_id
              });
            }
          },
          { sep: true },
          {
            label: "导出为 Markdown (.md)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "markdown", library_id: info.library_id, note_id: info.note_id });
            }
          },
          {
            label: "导出为 HTML (.html)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "html", library_id: info.library_id, note_id: info.note_id });
            }
          },
          {
            label: "导出为 PDF (.pdf)",
            icon: "download",
            onSelect: () => {
              flushShadowDraftNow();
              postHost({ type: "export_note", format: "pdf", library_id: info.library_id, note_id: info.note_id });
            }
          },
          { sep: true },
          {
            label: info.read_only ? "取消只读" : "设为只读",
            icon: info.read_only ? "unlock" : "lock",
            onSelect: () => {
              postHost({
                type: "toggle_note_read_only",
                library_id: info.library_id,
                note_id: info.note_id
              });
            }
          },
          {
            label: "重命名笔记",
            onSelect: () => openTextPromptPopover("重命名笔记", "输入新标题", info.title, (title) => {
              postHost({ type: "rename_note", library_id: info.library_id, note_id: info.note_id, title });
            })
          },
          {
            label: "删除笔记",
            icon: "trash",
            danger: true,
            onSelect: () => openConfirmPopover("删除笔记", `确定删除「${info.title}」吗？`, () => {
              postHost({ type: "delete_note", library_id: info.library_id, note_id: info.note_id });
            })
          }
        ]);
      }
    }
  }
);

const commonCallbacks = {
  getLibraryId: () => state.libraryId,
  getScrollContainer: () => dom.scroll,
  onDocChanged: markDocumentDirty,
  onImeState: (composing) => {
    state.composing = composing;
    postHost({ type: "ime_state", composing });
    if (!composing && state.pendingFlush) flushShadowDraftNow();
  },
  onFindStatus: (st) => {
    const count = st.count || 0;
    const active = st.active || 0;
    const totalLabel = st.capped ? `${count}+` : String(count);
    dom.findCount.textContent = count > 0 ? `${active}/${totalLabel}` : "0/0";
    postHost({ type: "find_status", count, active });
  },
  onPasteImage: () => postHost({ type: "paste_image", doc_session_id: state.docSessionId }),
  onRequestInsertImage: () => postHost({ type: "request_insert_image", doc_session_id: state.docSessionId }),
  onOpenExternalUrl: (url) => postHost({ type: "open_external_url", url }),
  onDownloadCodeBlock: (code, lang) => {
    const suggested_name = buildCodeDownloadFilename(dom.docTitle ? dom.docTitle.value : "", lang);
    postHost({ type: "download_code_block", code: String(code || ""), suggested_name });
  },
  onActiveCodeChanged: (st) => {
    postHost({
      type: "active_code_changed",
      active: !!st.active,
      wrap: !!st.wrap,
      folded: !!st.folded
    });
  },
  onOpenFind: openFindBar,
  onSaveNow: () => {
    flushShadowDraftNow();
    postHost({ type: "save_now" });
  },
  onOpenLightbox: openLightbox,
  onStartImageDrag: startImageDrag,
  onSelectionChanged: () => {
    if (state.mode === "rich") {
      if (!state.selectionUiRaf) {
        state.selectionUiRaf = requestAnimationFrame(() => {
          state.selectionUiRaf = 0;
          if (state.mode === "rich") {
            updateFloatingBars();
            updateTopbarState();
          }
        });
      }
    }
  },
  onSourceScroll: () => {
    if (!state.isScrolling) state.isScrolling = true;
    if (!state.scrollRaf) {
      state.scrollRaf = requestAnimationFrame(() => {
        state.scrollRaf = 0;
        if (state.mode === "source") {
          updateScrollFooterPill();
          updateTocScrollSpy();
        }
      });
    }
    if (state.scrollEndTimer) clearTimeout(state.scrollEndTimer);
    state.scrollEndTimer = setTimeout(() => {
      state.isScrolling = false;
      state.scrollEndTimer = null;
      if (state.mode === "source") {
        updateScrollFooterPill();
        updateTocScrollSpy();
        revealActiveTocItemIfPinned();
        saveScrollPosition();
      }
    }, 120);
  },
  onSourceScrollEnd: () => {
    state.isScrolling = false;
    if (state.scrollEndTimer) {
      clearTimeout(state.scrollEndTimer);
      state.scrollEndTimer = null;
    }
    if (state.mode === "source") {
      updateScrollFooterPill();
      updateTocScrollSpy();
      revealActiveTocItemIfPinned();
      saveScrollPosition();
    }
  },
  onEditMathBlock: (pos, tex, rect) => {
    openMathPopover({
      initialTex: tex,
      displayMode: true,
      anchorRect: rect,
      onCommit: (nextTex) => {
        if (!nextTex) richEditor.deleteNodeAt(pos);
        else richEditor.setNodeAttrAt(pos, { tex: nextTex });
      }
    });
  },
  onEditInlineMath: (pos, tex, rect) => {
    openMathPopover({
      initialTex: tex,
      displayMode: false,
      anchorRect: rect,
      onCommit: (nextTex) => {
        if (!nextTex) richEditor.deleteNodeAt(pos);
        else richEditor.setNodeAttrAt(pos, { tex: nextTex });
      }
    });
  },
  onInsertInlineMath: () => {
    const ctx = richEditor.getSelectionLinkContext();
    openMathPopover({
      initialTex: ctx.text.trim() || "x^2 + y^2 = z^2",
      displayMode: false,
      anchorRect: ctx.rect,
      onCommit: (nextTex) => {
        if (nextTex) richEditor.insertInlineMath(nextTex);
      }
    });
  },
  onOpenLink: () => {
    const ctx = richEditor.getSelectionLinkContext();
    openLinkPopover(ctx.text, ctx.href, ctx.rect, (label, url) => {
      richEditor.applyLink(ctx.from, ctx.to, label, url);
    });
  }
};

const richEditor = createRichEditor(dom.richRoot, commonCallbacks);
let sourceEditorInstance = null;
function getSourceEditor() {
  if (!sourceEditorInstance) {
    sourceEditorInstance = createSourceEditor(dom.sourceHost, commonCallbacks);
  }
  return sourceEditorInstance;
}

// =========================================================================
// Mode Switching & Document Loading
// =========================================================================
function applyEditorMode(nextMode, forceRichOverride) {
  const effectiveMode = nextMode === "reading" ? "rich" : nextMode;
  if (effectiveMode === state.mode) {
    dom.app.setAttribute("data-mode", nextMode === "reading" ? "reading" : state.mode);
    dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
    richEditor.setReadOnly(state.readOnly);
    if (sourceEditorInstance) sourceEditorInstance.setReadOnly(state.readOnly);
    updateTopbarState();
    return;
  }

  const anchorByte = state.hasNote
    ? (state.mode === "source"
      ? (sourceEditorInstance ? sourceEditorInstance.getVisibleAnchorByteOffset() : 0)
      : richEditor.getVisibleAnchorByteOffset())
    : 0;
  const currentMd = serializeDocument();
  noteTransition.cancel();
  state.mode = effectiveMode;
  dom.app.setAttribute("data-mode", nextMode === "reading" ? "reading" : effectiveMode);
  dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
  hideFloatingOverlays();

  if (state.hasNote) {
    if (effectiveMode === "source") {
      dom.scroll.hidden = true;
      dom.sourceWrap.hidden = false;
      const se = getSourceEditor();
      se.setDocument(currentMd, state.readOnly);
      if (anchorByte > 0) se.scrollToByteOffset(anchorByte);
    } else {
      if (forceRichOverride) {
        state.autoTiered = false;
        dom.tierBanner.hidden = true;
      }
      dom.sourceWrap.hidden = true;
      dom.scroll.hidden = false;
      autoResizeTitle();
      richEditor.setDocument(currentMd, { readOnly: state.readOnly });
      setLargeDocFlag(utf8Len(currentMd) >= LAZY_DOC_BYTES || richEditor.getBlockCount() >= LAZY_DOC_BLOCKS);
      if (anchorByte > 0) richEditor.scrollToByteOffset(anchorByte);
    }
  }
  updateTopbarState();
  updateDocStats();
  emitOutlineNow(true);
}

function estimateBlockCount(markdown) {
  const lines = String(markdown || "").split(/\r?\n/);
  let blocks = 0;
  let inBlank = true;
  for (let i = 0; i < lines.length; i++) {
    const blank = lines[i].trim() === "";
    if (!blank && inBlank) blocks += 1;
    inBlank = blank;
  }
  return blocks;
}

function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
}

function formatVersionTime(ms) {
  if (!Number.isFinite(ms) || ms <= 0) return "";
  const d = new Date(ms);
  const p = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

function formatVersionBytes(b) {
  const n = +b || 0;
  return n < 1024 ? `${n} B` : n < 1048576 ? `${(n / 1024).toFixed(1)} KB` : `${(n / 1048576).toFixed(2)} MB`;
}

function openVersionDrawer() {
  if (!dom.versionDrawer || !state.hasNote || state.docKind !== "note") return;
  dom.versionDrawer.hidden = false;
  dom.btnVersions?.setAttribute("data-active", "true");
  state.previewVersionId = null;
  if (dom.versionPreview) dom.versionPreview.hidden = true;
  if (dom.versionList) dom.versionList.hidden = false;
  postHost({ type: "list_note_versions" });
}

function closeVersionDrawer() {
  if (dom.versionDrawer) dom.versionDrawer.hidden = true;
  dom.btnVersions?.setAttribute("data-active", "false");
  state.previewVersionId = null;
}

function promptArchiveVersion(anchorEl = null) {
  if (!state.hasNote || state.docKind !== "note") return;
  let inp;
  const anchor = anchorEl || (dom.versionDrawer && !dom.versionDrawer.hidden ? dom.versionArchiveBtn : null) || dom.btnVersions || dom.btnMore;
  const anchorRect = anchor && typeof anchor.getBoundingClientRect === "function" ? anchor.getBoundingClientRect() : null;
  openPopoverAt("存档当前版本", anchorRect, (body) => {
    inp = el("input", "zw-field-input");
    inp.type = "text";
    inp.placeholder = "版本说明（留空自动命名）";
    inp.onkeydown = (ev) => {
      if (ev.key === "Enter") { ev.preventDefault(); state.popoverAction?.(); }
      else if (ev.key === "Escape") { ev.preventDefault(); closePopover(); }
    };
    body.appendChild(inp);
    setTimeout(() => inp.focus(), 10);
  }, () => {
    const label = inp ? inp.value.trim() : "";
    closePopover();
    flushShadowDraftNow();
    postHost({ type: "archive_note_version", label });
  }, "存档");
}

function renderNoteVersions(versions) {
  const list = dom.versionList;
  if (!list) return;
  list.innerHTML = "";
  if (!versions.length) {
    list.appendChild(el("div", "zw-version-empty", "暂无存档版本，点击右上角「存档当前版本」创建快照。"));
    return;
  }
  const ro = state.readOnly;
  const btn = (txt, cls, fn, dis) => {
    const b = el("button", "zw-version-action-btn" + (cls ? " " + cls : ""), txt);
    b.type = "button";
    b.disabled = !!dis;
    b.onclick = fn;
    return b;
  };
  for (const v of versions) {
    const card = el("div", "zw-version-item");
    const top = el("div", "zw-version-item-top");
    top.appendChild(el("span", "zw-version-badge", `V${v.version_number}`));
    if (v.auto_backup) top.appendChild(el("span", "zw-version-badge zw-version-badge-auto", "自动备份"));
    const lbl = el("span", "zw-version-label", v.label || `V${v.version_number}`);
    lbl.title = lbl.textContent;
    top.appendChild(lbl);
    card.appendChild(top);
    card.appendChild(el("div", "zw-version-meta", [formatVersionTime(v.created_at), formatVersionBytes(v.body_bytes), v.title].filter(Boolean).join(" · ")));
    const acts = el("div", "zw-version-actions");
    acts.append(
      btn("预览", "", () => postHost({ type: "load_note_version", version_id: v.id })),
      btn("切换", "zw-version-action-primary", () => {
        if (ro) return showToast("只读笔记无法切换版本，请先解锁", true);
        flushShadowDraftNow();
        postHost({ type: "switch_note_version", version_id: v.id });
        closeVersionDrawer();
      }, ro),
      btn("删除", "zw-version-action-danger", () => postHost({ type: "delete_note_version", version_id: v.id }))
    );
    card.appendChild(acts);
    list.appendChild(card);
  }
}

function showVersionPreview(v) {
  if (!dom.versionPreview || !dom.versionList) return;
  state.previewVersionId = v.id;
  if (dom.versionPreviewMeta) dom.versionPreviewMeta.textContent = [`V${v.version_number}`, v.label, v.auto_backup && "自动备份", formatVersionTime(v.created_at)].filter(Boolean).join(" · ");
  if (dom.versionPreviewTitle) dom.versionPreviewTitle.textContent = v.title || "";
  if (dom.versionPreviewBody) dom.versionPreviewBody.textContent = v.body_md || "";
  if (dom.versionSwitch) dom.versionSwitch.disabled = state.readOnly;
  dom.versionList.hidden = true;
  dom.versionPreview.hidden = false;
}

async function handleLoadDocument(msg) {
  const gen = ++state.loadGeneration;
  flushPendingTitleNow();
  if (state.hasUserMutation) flushShadowDraftNow();
  else saveScrollPosition();

  let markdown = "";
  if (typeof msg.inline_markdown === "string") {
    markdown = msg.inline_markdown;
  } else {
    try {
      const resp = await fetch("/session/body.md?rev=" + encodeURIComponent(String(msg.revision_token || 0)), {
        cache: "no-store"
      });
      if (gen !== state.loadGeneration) return;
      if (!resp.ok) throw new Error("HTTP " + resp.status);
      markdown = await resp.text();
      if (gen !== state.loadGeneration) return;
    } catch (_err) {
      if (gen === state.loadGeneration) showToast("加载笔记内容失败，请重试", true);
      return;
    }
  }
  state.pendingHoverTarget = null;

  const prevHasNote = state.hasNote;
  const prevNoteKey = state.noteKey;
  const prevMode = state.mode;
  const nextNoteKey = msg.note_key || "";
  if (nextNoteKey !== state.noteKey && typeof closeVersionDrawer === "function") {
    closeVersionDrawer();
  }
  const shouldAnimate =
    !state.sidebarOnly &&
    state.hasCompletedFirstLoad &&
    (prevHasNote ? prevNoteKey !== nextNoteKey : !!nextNoteKey);
  let switchDirection = 1;
  if (
    state.pendingSwitch &&
    state.pendingSwitch.toKey === nextNoteKey &&
    performance.now() - state.pendingSwitch.at < 4000
  ) {
    switchDirection = state.pendingSwitch.direction;
  } else if (prevNoteKey && nextNoteKey && prevNoteKey !== nextNoteKey) {
    switchDirection = sidebar.getNoteDirection(prevNoteKey, nextNoteKey);
  }
  state.pendingSwitch = null;

  const switchSnapshot = shouldAnimate
    ? noteTransition.captureSnapshot({ mode: prevMode, hasNote: prevHasNote })
    : null;

  state.docSessionId = msg.doc_session_id || 0;
  state.noteKey = nextNoteKey;
  state.libraryId = msg.library_id || "";
  state.docKind = msg.doc_kind || "note";
  state.filePath = msg.file_path || "";
  state.readOnly = !!msg.read_only;
  state.canLock = msg.can_lock !== false;
  state.createdAt = msg.created_at || 0;
  state.updatedAt = msg.updated_at || 0;
  state.headingNumbering = msg.heading_numbering !== false;
  state.compact = !!msg.compact;
  state.requestedMode = msg.mode || "rich";
  state.hasUserMutation = false;
  state.dirtyNotified = false;
  state.lastSyncedEditSeq = state.editSeq;
  state.composing = false;
  state.pendingFlush = false;
  state.originalMarkdown = markdown;
  hideFloatingOverlays();

  dom.docTitle.value = msg.title || "";
  dom.app.setAttribute("data-doc-kind", state.docKind);
  if (dom.scratchpadFooter) dom.scratchpadFooter.hidden = state.docKind !== "scratchpad";
  if (dom.conflictBanner && !isLocalDoc()) dom.conflictBanner.hidden = true;

  dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
  dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
  dom.app.setAttribute("data-compact", state.compact ? "true" : "false");
  setFloatingMode(!!msg.floating);

  if (!state.sidebarUserSet && !state.floating && (state.compact || state.sidebarOverlay)) {
    setSidebarOpen(false, false);
  }

  const byteCount = utf8Len(markdown);
  const blockCount = estimateBlockCount(markdown);
  const shouldTierSource = byteCount > LARGE_DOC_BYTES || blockCount > LARGE_DOC_BLOCKS;
  setLargeDocFlag(byteCount >= LAZY_DOC_BYTES || blockCount >= LAZY_DOC_BLOCKS);

  if (shouldTierSource && state.requestedMode !== "source") {
    state.autoTiered = true;
    state.mode = "source";
    dom.tierText.textContent = "文档较大（" + Math.round(byteCount / 1024) + " KB），已自动启用 CodeMirror 极速源码模式";
    dom.tierBanner.hidden = false;
  } else {
    state.autoTiered = false;
    state.mode = state.requestedMode === "source" ? "source" : "rich";
    dom.tierBanner.hidden = true;
  }

  dom.app.setAttribute("data-mode", state.requestedMode === "reading" ? "reading" : state.mode);
  renderEmptyState(false);
  if (state.mode !== "source") {
    autoResizeTitle();
  }

  const cachedScroll = state.noteKey ? (state.noteScrollCache.get(state.noteKey) || 0) : 0;
  if (state.mode === "source") {
    const se = getSourceEditor();
    se.setDocument(markdown, state.readOnly);
    se.setScrollTop(cachedScroll);
  } else {
    richEditor.setDocument(markdown, { readOnly: state.readOnly });
    dom.scroll.scrollTop = cachedScroll;
    if (cachedScroll > 0) richEditor.syncSelectionToVisibleTop();
  }
  updateScrollFooterPill();

  if (state.noteKey) {
    sidebar.setActiveNoteKey(state.noteKey);
    const known = sidebar.syncNoteMeta(state.noteKey, {
      title: msg.title || "",
      read_only: state.readOnly
    });
    if (!known) postHost({ type: "request_workspace" });
  }

  emitOutlineNow(true);
  updateTopbarState();
  updateBreadcrumb();
  if (state.statsTimer) {
    clearTimeout(state.statsTimer);
    state.statsTimer = null;
  }
  updateDocStats();
  postHost({ type: "active_code_changed", active: false, wrap: false, folded: false });

  if (state.pendingReveal) {
    const req = state.pendingReveal;
    if (!req.note_key || req.note_key === state.noteKey) {
      state.pendingReveal = null;
      if (state.mode === "source") {
        getSourceEditor().revealByteRange(req.start_byte, req.end_byte, req.query);
      } else {
        richEditor.revealByteRange(req.start_byte, req.end_byte, req.query);
      }
    }
  }

  state.hasCompletedFirstLoad = true;
  if (shouldAnimate) {
    noteTransition.commit(switchSnapshot, {
      mode: state.mode,
      hasNote: true,
      direction: switchDirection,
      animateBreadcrumb: true,
      animateTocRail: state.tocMode === "rail" && !state.tocHoverOpen,
      animateTocList: state.tocMode === "pinned"
    });
  }
}

function clearImageMergeHighlights() {
  dom.richRoot.querySelectorAll(".zw-image-merge-target").forEach((el) => {
    el.classList.remove("zw-image-merge-target");
  });
}

function showHorizontalDropIndicator(pmRect, scrollRect, lineY) {
  const clampedY = Math.max(scrollRect.top + 2, Math.min(scrollRect.bottom - 4, lineY));
  dom.dropIndicator.setAttribute("data-orientation", "horizontal");
  dom.dropIndicator.style.left = Math.round(pmRect.left) + "px";
  dom.dropIndicator.style.width = Math.round(pmRect.width) + "px";
  dom.dropIndicator.style.height = "2px";
  dom.dropIndicator.style.top = Math.round(clampedY) + "px";
  dom.dropIndicator.hidden = false;
}

function showVerticalDropIndicator(targetRect, scrollRect, side) {
  const top = Math.max(scrollRect.top + 4, targetRect.top);
  const bottom = Math.min(scrollRect.bottom - 4, targetRect.bottom);
  const height = Math.max(24, bottom - top);
  const x = side === "left" ? targetRect.left - 5 : targetRect.right + 3;
  dom.dropIndicator.setAttribute("data-orientation", "vertical");
  dom.dropIndicator.style.left = Math.round(x) + "px";
  dom.dropIndicator.style.top = Math.round(top) + "px";
  dom.dropIndicator.style.width = "3px";
  dom.dropIndicator.style.height = Math.round(height) + "px";
  dom.dropIndicator.hidden = false;
}

function resolveImageDropPlan(clientX, clientY, dragSource) {
  const scrollRect = dom.scroll.getBoundingClientRect();
  if (clientY < scrollRect.top + 40) {
    dom.scroll.scrollTop = Math.max(0, dom.scroll.scrollTop - 12);
  } else if (clientY > scrollRect.bottom - 40) {
    dom.scroll.scrollTop += 12;
  }
  const pm = dom.richRoot.querySelector(".ProseMirror");
  const children = getPmTopLevelElements();
  if (!pm || children.length === 0) return null;
  const pmRect = pm.getBoundingClientRect();

  clearImageMergeHighlights();

  // 1. Check if hovering over a single image_block to merge side-by-side (left/right)
  for (let i = 0; i < children.length; i++) {
    if (dragSource.kind === "image_block" && i === dragSource.blockIndex) continue;
    const el = children[i];
    if (!el.classList.contains("zw-image-card")) continue;
    const frame = el.querySelector(".zw-image-frame") || el;
    const r = frame.getBoundingClientRect();
    // Generous horizontal hit zone across the card's vertical band (inner 76% of height avoids interfering with above/below gaps)
    const padY = Math.min(20, r.height * 0.14);
    if (clientY >= r.top + padY && clientY <= r.bottom - padY && clientX >= pmRect.left - 16 && clientX <= pmRect.right + 16) {
      const side = clientX < r.left + r.width / 2 ? "left" : "right";
      frame.classList.add("zw-image-merge-target");
      showVerticalDropIndicator(r, scrollRect, side);
      return { type: "merge", targetIndex: i, side };
    }
  }

  // 2. If dragging an image inside an image_row over its own sibling -> swap left/right
  if (dragSource.kind === "image_row_item") {
    const rowEl = children[dragSource.blockIndex];
    if (rowEl && rowEl.classList.contains("zw-image-row")) {
      const siblingIdx = dragSource.itemIndex === 0 ? 1 : 0;
      const sibEl = rowEl.querySelector(`.zw-image-row-item[data-item-idx="${siblingIdx}"]`);
      if (sibEl) {
        const sr = sibEl.getBoundingClientRect();
        if (clientY >= sr.top && clientY <= sr.bottom && clientX >= sr.left && clientX <= sr.right) {
          sibEl.classList.add("zw-image-merge-target");
          showVerticalDropIndicator(sr, scrollRect, siblingIdx === 0 ? "left" : "right");
          return { type: "swap", blockIndex: dragSource.blockIndex };
        }
      }
    }
  }

  // 3. Default: horizontal gap between top-level blocks (reorder or extract out of row)
  let nextTarget = children.length;
  let lineY = children[children.length - 1].getBoundingClientRect().bottom + 2;
  for (let i = 0; i < children.length; i++) {
    const r = children[i].getBoundingClientRect();
    if (clientY < r.top + r.height / 2) {
      nextTarget = i;
      lineY = r.top - 2;
      break;
    }
  }
  showHorizontalDropIndicator(pmRect, scrollRect, lineY);
  return { type: "gap", toIndex: nextTarget };
}

function startImageDrag(spec) {
  if (state.mode !== "rich" || state.readOnly || state.blockHandle.dragging) return;
  const ev = spec.startEvent;
  const startX = ev.clientX;
  const startY = ev.clientY;
  let dragging = false;
  let plan = null;
  let ghost = null;

  const onMove = (moveEv) => {
    if (!dragging && Math.hypot(moveEv.clientX - startX, moveEv.clientY - startY) >= 6) {
      dragging = true;
      state.blockHandle.dragging = true;
      closeBlockMenu();
      dom.bubbleBar.hidden = true;
      dom.tableBar.hidden = true;
      if (spec.sourceEl) spec.sourceEl.classList.add("zw-block-dragging");
      document.body.style.cursor = "grabbing";

      ghost = document.createElement("div");
      ghost.className = "zw-img-drag-ghost";
      const thumb = document.createElement("img");
      thumb.src = spec.src;
      thumb.alt = "";
      ghost.appendChild(thumb);
      document.body.appendChild(ghost);
    }
    if (dragging) {
      if (ghost) {
        ghost.style.left = Math.round(moveEv.clientX + 14) + "px";
        ghost.style.top = Math.round(moveEv.clientY + 14) + "px";
      }
      plan = resolveImageDropPlan(moveEv.clientX, moveEv.clientY, spec);
    }
  };

  const onUp = () => {
    window.removeEventListener("mousemove", onMove, true);
    window.removeEventListener("mouseup", onUp, true);
    document.body.style.cursor = "";
    dom.dropIndicator.hidden = true;
    dom.dropIndicator.removeAttribute("data-orientation");
    clearImageMergeHighlights();
    if (ghost) {
      ghost.remove();
      ghost = null;
    }
    if (spec.sourceEl) spec.sourceEl.classList.remove("zw-block-dragging");
    state.blockHandle.dragging = false;

    if (!dragging || !plan) return;
    if (spec.kind === "image_block") {
      if (plan.type === "merge") {
        richEditor.mergeImageBlocks(spec.blockIndex, plan.targetIndex, plan.side);
      } else if (plan.type === "gap" && plan.toIndex !== spec.blockIndex && plan.toIndex !== spec.blockIndex + 1) {
        richEditor.moveBlock(spec.blockIndex, plan.toIndex);
      }
    } else if (spec.kind === "image_row_item") {
      if (plan.type === "swap") {
        richEditor.swapImageRow(spec.blockIndex);
      } else if (plan.type === "merge") {
        richEditor.moveRowImageToBlock(spec.blockIndex, spec.itemIndex, plan.targetIndex, plan.side);
      } else if (plan.type === "gap") {
        richEditor.extractImageFromRow(spec.blockIndex, spec.itemIndex, plan.toIndex);
      }
    }
  };

  window.addEventListener("mousemove", onMove, true);
  window.addEventListener("mouseup", onUp, true);
}

// =========================================================================
// Global Events & Workbench Controls
// =========================================================================
function handleNotesSelectAll() {
  if (state.composing) return "ignored";
  const active = document.activeElement;
  if (active && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) {
    return "native";
  }
  if (state.sidebarOnly || !state.hasNote) return "handled";
  if (state.mode === "source") {
    getSourceEditor().selectAll();
  } else {
    richEditor.selectAll();
  }
  return "handled";
}

function handleNotesHistory(kind) {
  if (kind !== "undo" && kind !== "redo") return "ignored";
  if (state.composing) return "ignored";
  const active = document.activeElement;
  if (active && (active.tagName === "INPUT" || active.tagName === "TEXTAREA")) {
    return (!active.readOnly && !active.disabled) ? "native" : "ignored";
  }
  if (state.sidebarOnly || !state.hasNote || state.readOnly) return "ignored";
  if (state.mode === "source") {
    const se = getSourceEditor();
    se.execCommand(kind);
    se.focus();
  } else {
    richEditor.execCommand(kind);
    richEditor.focus();
  }
  return "handled";
}

function bindEvents() {
  // Sidebar backdrop & resizer
  dom.sidebarBackdrop.addEventListener("click", () => {
    if (state.sidebarOverlay) setSidebarOpen(false, false);
  });

  dom.sidebarResizer.addEventListener("mousedown", (ev) => {
    if (ev.button !== 0) return;
    ev.preventDefault();
    const startX = ev.clientX;
    const startW = dom.sidebar.getBoundingClientRect().width || 238;
    document.body.style.cursor = "col-resize";
    dom.app.classList.add("zw-resizing");

    const onMove = (e) => {
      applySidebarWidth(startW + (e.clientX - startX));
      emitLayoutState();
    };
    const onUp = (e) => {
      window.removeEventListener("mousemove", onMove, true);
      window.removeEventListener("mouseup", onUp, true);
      document.body.style.cursor = "";
      dom.app.classList.remove("zw-resizing");
      const finalW = applySidebarWidth(startW + (e.clientX - startX));
      writePref(STORAGE_KEYS.sidebarWidth, finalW);
      emitLayoutState();
    };
    window.addEventListener("mousemove", onMove, true);
    window.addEventListener("mouseup", onUp, true);
  });

  window.addEventListener("resize", () => {
    updateResponsiveSidebarMode();
    autoResizeTitle();
    syncDocAreaHeight();
    updateScrollFooterPill();
  });
  if (typeof ResizeObserver === "function" && dom.editorPane) {
    const paneObserver = new ResizeObserver(() => {
      syncDocAreaHeight();
      updateScrollFooterPill();
    });
    paneObserver.observe(dom.editorPane);
  }
  syncDocAreaHeight();

  // Floating minimap TOC hover & pin
  dom.tocRail.addEventListener("mouseenter", () => {
    if (state.tocMode === "rail" && state.headings.length > 0) {
      setTocHoverOpen(true);
    }
  });
  dom.tocRail.addEventListener("mouseleave", () => {
    if (state.tocMode === "rail") scheduleTocHoverClose();
  });
  dom.toc.addEventListener("mouseenter", () => {
    if (state.tocMode === "rail") cancelTocHoverTimer();
  });
  dom.toc.addEventListener("mouseleave", () => {
    if (state.tocMode === "rail") scheduleTocHoverClose();
  });
  dom.tocPin.addEventListener("click", () => {
    setTocMode(state.tocMode === "pinned" ? "rail" : "pinned");
  });
  dom.tocClose.addEventListener("click", () => {
    if (state.tocMode === "pinned") {
      setTocMode("rail");
    } else {
      setTocHoverOpen(false);
    }
  });
  dom.btnToc.addEventListener("click", () => {
    if (state.tocMode === "hidden") {
      setTocMode("rail");
      if (state.headings.length > 0) setTocHoverOpen(true);
    } else if (state.tocMode === "rail") {
      setTocMode("pinned");
    } else {
      setTocMode("rail");
    }
  });

  if (dom.btnVersions) {
    dom.btnVersions.addEventListener("click", (e) => {
      e.stopPropagation();
      if (!state.hasNote || state.docKind !== "note") return;
      if (dom.versionDrawer && !dom.versionDrawer.hidden) {
        closeVersionDrawer();
      } else {
        openVersionDrawer();
      }
    });
  }
  if (dom.versionClose) dom.versionClose.addEventListener("click", () => closeVersionDrawer());
  if (dom.versionArchiveBtn) dom.versionArchiveBtn.addEventListener("click", () => promptArchiveVersion(dom.versionArchiveBtn));
  if (dom.versionBack) {
    dom.versionBack.addEventListener("click", () => {
      state.previewVersionId = null;
      if (dom.versionPreview) dom.versionPreview.hidden = true;
      if (dom.versionList) dom.versionList.hidden = false;
    });
  }
  if (dom.versionSwitch) {
    dom.versionSwitch.addEventListener("click", () => {
      if (!state.previewVersionId) return;
      if (state.readOnly) {
        showToast("只读笔记无法切换版本，请先解锁", true);
        return;
      }
      flushShadowDraftNow();
      postHost({ type: "switch_note_version", version_id: state.previewVersionId });
      closeVersionDrawer();
    });
  }

  // Topbar controls
  dom.btnSidebar.addEventListener("mousedown", (e) => {
    if (e.button === 0) e.preventDefault();
  });
  dom.btnSidebar.addEventListener("click", (e) => {
    e.stopPropagation();
    if (state.floating) {
      postHost({ type: "toggle_floating_sidebar" });
    } else {
      setSidebarOpen(!state.sidebarOpen, true);
    }
  });
  if (dom.btnOpenTab) {
    dom.btnOpenTab.addEventListener("click", (e) => {
      e.stopPropagation();
      flushShadowDraftNow();
      postHost({ type: "open_in_tab" });
    });
  }
  if (dom.btnCloseFloat) {
    dom.btnCloseFloat.addEventListener("click", (e) => {
      e.stopPropagation();
      flushShadowDraftNow();
      postHost({ type: "request_dismiss" });
    });
  }
  dom.btnFind.addEventListener("click", () => (state.findOpen ? closeFindBar() : openFindBar()));
  const switchEditorMode = (next) => {
    if (!state.hasNote || state.mode === next) return;
    flushShadowDraftNow();
    state.requestedMode = next;
    applyEditorMode(next, next === "rich");
  };
  if (dom.btnModeRich) dom.btnModeRich.addEventListener("click", () => switchEditorMode("rich"));
  if (dom.btnModeSource) dom.btnModeSource.addEventListener("click", () => switchEditorMode("source"));
  if (dom.spModeRich) dom.spModeRich.addEventListener("click", () => switchEditorMode("rich"));
  if (dom.spModeSource) dom.spModeSource.addEventListener("click", () => switchEditorMode("source"));
  if (dom.conflictReload) dom.conflictReload.addEventListener("click", () => postHost({ type: "reload_external" }));
  if (dom.conflictOverwrite) dom.conflictOverwrite.addEventListener("click", () => {
    flushShadowDraftNow();
    postHost({ type: "force_save_external" });
  });
  if (dom.btnImportLib) dom.btnImportLib.addEventListener("click", (e) => {
    e.stopPropagation();
    openImportLibraryMenu(dom.btnImportLib);
  });
  if (dom.sidebarNewNoteBtn) {
    dom.sidebarNewNoteBtn.addEventListener("click", () => {
      const ws = sidebar.getWorkspace();
      const libs = (ws.libraries || []).filter((l) => !l.virtual_kind);
      let targetLib = libs[0] || null;
      let targetFolder = null;
      const activeKey = (state.hasNote && state.noteKey) ? state.noteKey : (ws.active_note_key || "");
      if (activeKey) {
        const [lid, nid] = activeKey.split(":");
        const activeLib = libs.find((l) => l.id === lid);
        if (activeLib) {
          targetLib = activeLib;
          const activeNote = (activeLib.notes || []).find((n) => n.id === nid);
          if (activeNote && activeNote.folder_id) targetFolder = activeNote.folder_id;
        }
      }
      if (targetLib) {
        if (!state.sidebarOnly) flushShadowDraftNow();
        if (state.sidebarOverlay) setSidebarOpen(false, false);
        postHost({ type: "create_note", library_id: targetLib.id, folder_id: targetFolder, title: "无标题笔记" });
      } else {
        openTextPromptPopover("新建笔记库", "请先输入笔记库名称", "", (name) => {
          postHost({ type: "create_library", name });
        });
      }
    });
  }
  dom.btnLock.addEventListener("click", () => {
    if (!state.hasNote || !state.canLock) return;
    flushShadowDraftNow();
    postHost({ type: "toggle_read_only" });
  });
  if (dom.sidebarMoreBtn) {
    dom.sidebarMoreBtn.addEventListener("mousedown", (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (state.dropdownOpen && state.dropdownAnchor === dom.sidebarMoreBtn) {
        closeDropdownMenu();
        return;
      }
      openDropdownMenu(dom.sidebarMoreBtn, [
        {
          label: "导出全部笔记…",
          icon: "download",
          onSelect: () => {
            flushShadowDraftNow();
            postHost({ type: "notes_backup_export" });
          }
        },
        {
          label: "导入备份包…",
          icon: "library",
          onSelect: () => postHost({ type: "notes_backup_import" })
        }
      ]);
    });
  }
  dom.btnMore.addEventListener("mousedown", (e) => {
    e.preventDefault();
    e.stopPropagation();
    if (!state.hasNote) return;
    if (state.dropdownOpen && state.dropdownAnchor === dom.btnMore) {
      closeDropdownMenu();
      return;
    }
    openDropdownMenu(dom.btnMore, [
      ...(isLocalDoc() ? [
        { label: "保存 (⌘S)", icon: "check", onSelect: () => { flushShadowDraftNow(); postHost({ type: "save_now" }); } },
        {
          label: "复制文件路径",
          icon: "copy",
          onSelect: () => {
            if (state.filePath) {
              copyTextFallback(state.filePath);
              showToast("已复制文件路径");
            }
          }
        },
        { label: "在访达中显示", icon: "folder", onSelect: () => postHost({ type: "reveal_external_in_finder" }) },
        { label: "重新加载磁盘文件", icon: "refresh", onSelect: () => postHost({ type: "reload_external" }) },
        { label: "收录到笔记库…", icon: "library", onSelect: () => openImportLibraryMenu(dom.btnMore) },
        { sep: true }
      ] : []),
      {
        label: state.widePage ? "标准阅读宽度" : "宽屏显示",
        icon: state.widePage ? "narrow" : "wide",
        onSelect: () => setWidePage(!state.widePage, true)
      },
      {
        label: "显示标题编号",
        icon: "hash",
        active: state.headingNumbering,
        onSelect: () => {
          state.headingNumbering = !state.headingNumbering;
          dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
          renderTocRail();
          renderTocList();
          if (state.docKind !== "scratchpad" && !isLocalDoc()) {
            postHost({ type: "update_notes_pref", key: "heading_numbering", value: state.headingNumbering ? "true" : "false" });
          }
        }
      },
      ...(state.docKind === "note" && state.hasNote ? [
        {
          label: "存档当前版本…",
          icon: "history",
          onSelect: () => promptArchiveVersion(dom.btnVersions || dom.btnMore)
        },
        {
          label: "版本历史与切换…",
          icon: "history",
          onSelect: () => openVersionDrawer()
        },
        { sep: true }
      ] : []),
      {
        label: "笔记排版设置…",
        icon: "settings",
        onSelect: () => postHost({ type: "open_notes_settings" })
      },
      {
        label: "复制全文为 Markdown",
        icon: "copy",
        onSelect: () => {
          const raw = serializeDocument();
          const output = state.headingNumbering
            ? applyHeadingNumbersToMarkdown(raw, { preserveExisting: true })
            : raw;
          copyTextFallback(output);
          showToast("已复制 Markdown");
        }
      },
      ...(state.docKind === "external_file" ? [] : [
        { sep: true },
        {
          label: "导出为 Markdown (.md)",
          icon: "download",
          onSelect: () => {
            flushShadowDraftNow();
            postHost({ type: "export_note", format: "markdown" });
          }
        },
        {
          label: "导出为 HTML (.html)",
          icon: "download",
          onSelect: () => {
            flushShadowDraftNow();
            postHost({ type: "export_note", format: "html" });
          }
        },
        {
          label: "导出为 PDF (.pdf)",
          icon: "download",
          onSelect: () => {
            flushShadowDraftNow();
            postHost({ type: "export_note", format: "pdf" });
          }
        }
      ])
    ]);
  });

  // Back to top / jump to bottom
  dom.btnTop.addEventListener("click", () => {
    if (state.mode === "source") {
      if (sourceEditorInstance) sourceEditorInstance.scrollToTop();
    } else {
      dom.scroll.scrollTo({ top: 0, behavior: "smooth" });
    }
  });
  if (dom.btnBottom) {
    dom.btnBottom.addEventListener("click", () => {
      if (state.mode === "source") {
        if (sourceEditorInstance) sourceEditorInstance.scrollToBottom();
      } else {
        dom.scroll.scrollTo({ top: Math.max(0, dom.scroll.scrollHeight - dom.scroll.clientHeight), behavior: "smooth" });
      }
    });
  }

  // Empty state quick actions
  dom.emptyNewLib.addEventListener("click", () => {
    openTextPromptPopover("新建笔记库", "输入笔记库名称", "", (name) => {
      postHost({ type: "create_library", name });
    });
  });
  dom.emptyNewNote.addEventListener("click", () => {
    const ws = sidebar.getWorkspace();
    const firstLib = (ws.libraries || []).find((l) => !l.virtual_kind);
    if (firstLib) {
      postHost({ type: "create_note", library_id: firstLib.id, folder_id: null, title: "无标题笔记" });
    } else {
      openTextPromptPopover("新建笔记库", "请先输入笔记库名称", "", (name) => {
        postHost({ type: "create_library", name });
      });
    }
  });

  // Full-path hover tooltip on document title for local/external Markdown files
  dom.docTitle.addEventListener("mouseenter", () => {
    if (isLocalDoc() && state.filePath) showPathTooltip(dom.docTitle, state.filePath);
  });
  dom.docTitle.addEventListener("mouseleave", hidePathTooltip);

  // Multiline auto-grow document title
  dom.docTitle.addEventListener("compositionstart", () => {
    state.composing = true;
    postHost({ type: "ime_state", composing: true });
  });
  dom.docTitle.addEventListener("compositionend", () => {
    state.composing = false;
    postHost({ type: "ime_state", composing: false });
  });
  dom.docTitle.addEventListener("input", () => {
    autoResizeTitle();
    if (state.readOnly || !state.hasNote) return;
    updateSaveStatus("dirty");
    if (!state.dirtyNotified) {
      state.dirtyNotified = true;
      postHost({ type: "dirty_state", dirty: true });
    }
    if (state.titleTimer) clearTimeout(state.titleTimer);
    state.titleTimer = setTimeout(() => {
      flushPendingTitleNow();
    }, 200);
  });
  dom.docTitle.addEventListener("blur", () => {
    flushPendingTitleNow();
  });
  dom.docTitle.addEventListener("keydown", (e) => {
    if (state.composing || e.isComposing || e.keyCode === 229) return;
    if (e.key === "Enter") {
      e.preventDefault();
      flushPendingTitleNow();
      richEditor.focus();
    } else if (e.key === "ArrowDown" && dom.docTitle.selectionEnd >= dom.docTitle.value.length) {
      e.preventDefault();
      richEditor.focus();
    }
  });

  // Find bar events
  dom.findInput.addEventListener("input", () => runCurrentFind("update"));
  dom.findInput.addEventListener("keydown", (e) => {
    if (e.key === "Enter") {
      e.preventDefault();
      runCurrentFind(e.shiftKey ? "prev" : "next");
    } else if (e.key === "Escape") {
      e.preventDefault();
      closeFindBar();
      if (state.mode === "source") getSourceEditor().focus();
      else richEditor.focus();
    }
  });
  dom.findCase.addEventListener("click", () => {
    state.findCaseSensitive = !state.findCaseSensitive;
    dom.findCase.setAttribute("data-active", state.findCaseSensitive ? "true" : "false");
    runCurrentFind("update");
  });
  dom.findPrev.addEventListener("click", () => runCurrentFind("prev"));
  dom.findNext.addEventListener("click", () => runCurrentFind("next"));
  dom.findClose.addEventListener("click", closeFindBar);

  // Slash menu keyboard capture (runs before ProseMirror keymap)
  dom.richRoot.addEventListener("keydown", (ev) => {
    if (!state.slash.open || state.composing || ev.isComposing || ev.keyCode === 229) return;
    const items = filterSlashItems(state.slash.filter);
    if (items.length === 0) return;
    if (ev.key === "ArrowDown") {
      ev.preventDefault();
      ev.stopPropagation();
      state.slash.selectedIndex = (state.slash.selectedIndex + 1) % items.length;
      const ctx = richEditor.getSlashContext();
      renderSlashMenu(items, (ctx && ctx.rect) || state.slash.anchorRect);
    } else if (ev.key === "ArrowUp") {
      ev.preventDefault();
      ev.stopPropagation();
      state.slash.selectedIndex = (state.slash.selectedIndex - 1 + items.length) % items.length;
      const ctx = richEditor.getSlashContext();
      renderSlashMenu(items, (ctx && ctx.rect) || state.slash.anchorRect);
    } else if (ev.key === "Enter" || ev.key === "Tab") {
      ev.preventDefault();
      ev.stopPropagation();
      executeSlashItem(items[state.slash.selectedIndex]);
    } else if (ev.key === "Escape") {
      ev.preventDefault();
      ev.stopPropagation();
      closeSlashMenu();
    } else if (state.slash.fromPlus && ev.key.length === 1 && !ev.metaKey && !ev.ctrlKey) {
      closeSlashMenu();
    }
  }, true);

  document.addEventListener("keydown", (ev) => {
    if (state.composing || ev.isComposing || ev.keyCode === 229) return;
    if ((ev.metaKey || ev.ctrlKey) && !ev.altKey) {
      const keyLower = ev.key.toLowerCase();
      if (keyLower === "f" && !ev.shiftKey) {
        ev.preventDefault();
        if (state.sidebarOnly) sidebar.setSearchOpen(true);
        else openFindBar();
        return;
      }
      if (keyLower === "s" && !ev.shiftKey) {
        ev.preventDefault();
        if (state.hasNote) {
          flushShadowDraftNow();
          postHost({ type: "save_now" });
        }
        return;
      }
      if ((keyLower === "z" || (keyLower === "y" && !ev.shiftKey)) && !ev.defaultPrevented) {
        const active = document.activeElement;
        const isNativeField = active && (active.tagName === "INPUT" || active.tagName === "TEXTAREA");
        if (!isNativeField && !state.sidebarOnly && state.hasNote && !state.readOnly) {
          ev.preventDefault();
          handleNotesHistory((keyLower === "y" || ev.shiftKey) ? "redo" : "undo");
          return;
        }
      }
    }
    if (!ev.metaKey && !ev.ctrlKey && !ev.altKey && !state.sidebarOnly && state.hasNote && state.mode === "rich") {
      const active = document.activeElement;
      const isNativeField = active && (active.tagName === "INPUT" || active.tagName === "TEXTAREA");
      const hasOpenOverlay = !dom.lightbox.hidden || !dom.popover.hidden || state.dropdownOpen || state.blockHandle.menuOpen || state.slash.open;
      if (!isNativeField && !hasOpenOverlay) {
        const key = ev.key;
        if (key === "PageDown" || key === "PageUp") {
          const dir = key === "PageDown" ? 1 : -1;
          const codeWrap = active && active.closest ? active.closest(".zw-code-editor-wrap") : null;
          const targetScroller = (codeWrap && codeWrap.scrollHeight > codeWrap.clientHeight + 2) ? codeWrap : dom.scroll;
          if (targetScroller) {
            ev.preventDefault();
            targetScroller.scrollBy({ top: dir * Math.max(120, Math.round(targetScroller.clientHeight * 0.85)), behavior: "smooth" });
            return;
          }
        } else if (state.readOnly && key === " ") {
          ev.preventDefault();
          dom.scroll.scrollBy({ top: (ev.shiftKey ? -1 : 1) * Math.max(120, Math.round(dom.scroll.clientHeight * 0.85)), behavior: "smooth" });
          return;
        } else if (state.readOnly && key === "Home") {
          ev.preventDefault();
          dom.scroll.scrollTo({ top: 0, behavior: "smooth" });
          return;
        } else if (state.readOnly && key === "End") {
          ev.preventDefault();
          dom.scroll.scrollTo({ top: Math.max(0, dom.scroll.scrollHeight - dom.scroll.clientHeight), behavior: "smooth" });
          return;
        }
      }
    }
    if (ev.key === "Escape") {
      if (state.sidebarOnly) {
        if (!dom.popover.hidden) { ev.preventDefault(); closePopover(); return; }
        if (state.dropdownOpen) { ev.preventDefault(); closeDropdownMenu(); return; }
        if (sidebar.isSearchOpen()) { ev.preventDefault(); sidebar.setSearchOpen(false); return; }
        ev.preventDefault();
        postHost({ type: "close_floating_sidebar" });
        return;
      }
      if (!dom.lightbox.hidden) { ev.preventDefault(); closeLightbox(); return; }
      if (!dom.popover.hidden) { ev.preventDefault(); closePopover(); return; }
      if (state.dropdownOpen) { ev.preventDefault(); closeDropdownMenu(); return; }
      if (state.blockHandle.menuOpen) { ev.preventDefault(); closeBlockMenu(); return; }
      if (state.slash.open) { ev.preventDefault(); closeSlashMenu(); return; }
      if (state.findOpen) { ev.preventDefault(); closeFindBar(); return; }
      if (dom.versionDrawer && !dom.versionDrawer.hidden) { ev.preventDefault(); closeVersionDrawer(); return; }
      if (!dom.bubbleBar.hidden) { dom.bubbleBar.hidden = true; return; }
      if (state.sidebarOverlay && state.sidebarOpen) { setSidebarOpen(false, false); return; }
      if (state.floating && state.floatingSidebarOpen) {
        ev.preventDefault();
        postHost({ type: "close_floating_sidebar" });
        return;
      }
      postHost({ type: "request_dismiss" });
    }
  });

  // Close version drawer on outside click (capture phase so stopPropagation inside editor/toolbar cannot block it)
  document.addEventListener("mousedown", (ev) => {
    if (!dom.versionDrawer || dom.versionDrawer.hidden) return;
    if (dom.popover && !dom.popover.hidden) return;
    const target = ev.target;
    if (dom.versionDrawer.contains(target)) return;
    if (dom.btnVersions && dom.btnVersions.contains(target)) return;
    closeVersionDrawer();
  }, true);

  // Close menus on outside click
  document.addEventListener("mousedown", (ev) => {
    hidePathTooltip();
    if (state.blockHandle.menuOpen && !dom.blockMenu.contains(ev.target) && !dom.blockHandle.contains(ev.target)) {
      closeBlockMenu();
    }
    if (state.dropdownOpen && !dom.dropdownMenu.contains(ev.target) && !dom.btnMore.contains(ev.target)) {
      closeDropdownMenu();
    }
    if (state.slash.fromPlus && state.slash.open && !dom.slashMenu.contains(ev.target) && !dom.blockAdd.contains(ev.target)) {
      closeSlashMenu();
    }
  });

  // Hover tracking for dual left-gutter block handles (+ and ⋮⋮)
  const resolveHoveredBlock = () => {
    state.hoverRaf = 0;
    if (state.mode !== "rich" || state.readOnly || state.docKind === "scratchpad" || state.blockHandle.dragging || state.blockHandle.menuOpen || !state.hasNote || state.isScrolling) return;
    const pm = dom.richRoot.querySelector(".ProseMirror");
    if (!pm || pm.children.length === 0) { hideBlockGutter(); return; }
    let matchIdx = -1;
    let node = state.pendingHoverTarget;
    state.pendingHoverTarget = null;
    while (node && node !== pm && node !== dom.scroll) {
      if (node.parentElement === pm) {
        matchIdx = Array.prototype.indexOf.call(pm.children, node);
        break;
      }
      node = node.parentElement;
    }
    if (matchIdx === -1) {
      // Binary search by Y when pointer is in the left margin beside ProseMirror
      const children = pm.children;
      const y = state.pendingHoverY;
      let lo = 0;
      let hi = children.length - 1;
      while (lo <= hi) {
        const mid = (lo + hi) >> 1;
        const r = children[mid].getBoundingClientRect();
        if (y < r.top - 4) hi = mid - 1;
        else if (y > r.bottom + 4) lo = mid + 1;
        else { matchIdx = mid; break; }
      }
    }
    if (matchIdx === -1) hideBlockGutter();
    else if (matchIdx !== state.blockHandle.hoveredIndex || dom.blockGutter.hidden) {
      positionBlockGutterForIndex(matchIdx);
    }
  };

  dom.scroll.addEventListener("mousemove", (ev) => {
    if (state.mode !== "rich" || state.readOnly || state.docKind === "scratchpad" || state.blockHandle.dragging || state.blockHandle.menuOpen || !state.hasNote || state.isScrolling) return;
    state.pendingHoverTarget = ev.target;
    state.pendingHoverY = ev.clientY;
    if (!state.hoverRaf) {
      state.hoverRaf = requestAnimationFrame(resolveHoveredBlock);
    }
  }, { passive: true });

  dom.scroll.addEventListener("click", (ev) => {
    if (
      ev.button !== 0 ||
      !state.hasNote ||
      state.mode !== "rich" ||
      state.readOnly ||
      state.blockHandle.dragging
    ) {
      return;
    }
    const scrollRect = dom.scroll.getBoundingClientRect();
    if (ev.clientX >= scrollRect.left + dom.scroll.clientWidth) return;
    const sel = window.getSelection && window.getSelection();
    if (sel && !sel.isCollapsed) return;
    const pm = dom.richRoot.querySelector(".ProseMirror");
    const isEmptyArea =
      ev.target === dom.scroll ||
      ev.target === dom.docStage ||
      ev.target === dom.richRoot ||
      ev.target === pm;
    if (!isEmptyArea) return;
    const lastChild = pm && pm.lastElementChild;
    const isBelowLast = !lastChild || ev.clientY >= lastChild.getBoundingClientRect().bottom - 2;
    if (isBelowLast) {
      richEditor.focusOrAppendTrailingParagraph();
    } else if (state.docKind === "scratchpad" && ev.target !== pm) {
      richEditor.focus();
    }
  });

  dom.app.addEventListener("mouseleave", () => {
    if (!state.blockHandle.dragging && !state.blockHandle.menuOpen) hideBlockGutter();
  });

  // Quick-add (+) gutter button
  dom.blockAdd.addEventListener("mousedown", (ev) => {
    if (ev.button !== 0 || state.mode !== "rich" || state.readOnly) return;
    const idx = state.blockHandle.hoveredIndex;
    if (idx < 0) return;
    ev.preventDefault();
    ev.stopPropagation();
    closeBlockMenu();
    const rect = richEditor.insertEmptyBlockNear(idx, ev.altKey);
    openSlashMenuFromPlus(rect);
  });

  // Draggable block handle (⋮⋮): click -> block menu, drag (>4px) -> reorder blocks
  dom.blockHandle.addEventListener("mousedown", (ev) => {
    if (ev.button !== 0 || state.mode !== "rich" || state.readOnly) return;
    const fromIndex = state.blockHandle.hoveredIndex;
    if (fromIndex < 0) return;
    ev.preventDefault();
    ev.stopPropagation();

    const startX = ev.clientX;
    const startY = ev.clientY;
    let dragging = false;
    let targetIndex = fromIndex;
    let imageMergePlan = null;
    const sourceEl = getPmTopLevelElements()[fromIndex] || null;
    const isSourceImage = richEditor.getTopLevelBlockType(fromIndex) === "image_block";

    const updateDropTarget = (clientX, clientY) => {
      if (isSourceImage) {
        const p = resolveImageDropPlan(clientX, clientY, { kind: "image_block", blockIndex: fromIndex });
        if (p && p.type === "merge") {
          imageMergePlan = p;
          return;
        }
        imageMergePlan = null;
        if (p && p.type === "gap") {
          targetIndex = p.toIndex;
        }
        return;
      }

      const scrollRect = dom.scroll.getBoundingClientRect();
      if (clientY < scrollRect.top + 40) {
        dom.scroll.scrollTop = Math.max(0, dom.scroll.scrollTop - 12);
      } else if (clientY > scrollRect.bottom - 40) {
        dom.scroll.scrollTop += 12;
      }
      const pm = dom.richRoot.querySelector(".ProseMirror");
      const children = getPmTopLevelElements();
      if (!pm || children.length === 0) return;
      const pmRect = pm.getBoundingClientRect();

      let nextTarget = children.length;
      let lineY = children[children.length - 1].getBoundingClientRect().bottom + 2;
      for (let i = 0; i < children.length; i++) {
        const r = children[i].getBoundingClientRect();
        if (clientY < r.top + r.height / 2) {
          nextTarget = i;
          lineY = r.top - 2;
          break;
        }
      }
      targetIndex = nextTarget;
      showHorizontalDropIndicator(pmRect, scrollRect, lineY);
    };

    const onMove = (moveEv) => {
      if (!dragging && Math.hypot(moveEv.clientX - startX, moveEv.clientY - startY) > 4) {
        dragging = true;
        state.blockHandle.dragging = true;
        closeBlockMenu();
        dom.bubbleBar.hidden = true;
        dom.tableBar.hidden = true;
        if (sourceEl) sourceEl.classList.add("zw-block-dragging");
        document.body.style.cursor = "grabbing";
      }
      if (dragging) updateDropTarget(moveEv.clientX, moveEv.clientY);
    };

    const onUp = () => {
      window.removeEventListener("mousemove", onMove, true);
      window.removeEventListener("mouseup", onUp, true);
      document.body.style.cursor = "";
      dom.dropIndicator.hidden = true;
      dom.dropIndicator.removeAttribute("data-orientation");
      clearImageMergeHighlights();
      if (sourceEl) sourceEl.classList.remove("zw-block-dragging");
      state.blockHandle.dragging = false;

      if (dragging) {
        if (imageMergePlan && imageMergePlan.type === "merge") {
          richEditor.mergeImageBlocks(fromIndex, imageMergePlan.targetIndex, imageMergePlan.side);
          const landed = imageMergePlan.targetIndex > fromIndex ? imageMergePlan.targetIndex - 1 : imageMergePlan.targetIndex;
          positionBlockGutterForIndex(landed);
        } else if (targetIndex !== fromIndex && targetIndex !== fromIndex + 1) {
          richEditor.moveBlock(fromIndex, targetIndex);
          const landed = targetIndex > fromIndex ? targetIndex - 1 : targetIndex;
          positionBlockGutterForIndex(landed);
        }
      } else {
        if (state.blockHandle.menuOpen && state.blockHandle.menuIndex === fromIndex) closeBlockMenu();
        else openBlockMenu(fromIndex);
      }
    };

    window.addEventListener("mousemove", onMove, true);
    window.addEventListener("mouseup", onUp, true);
  });

  window.addEventListener("blur", () => {
    hidePathTooltip();
    flushShadowDraftNow();
  });
  dom.tree.addEventListener("scroll", hidePathTooltip, { passive: true });

  // Bubble bar block-type switcher & formatting buttons
  dom.bubbleTurn.addEventListener("mousedown", (ev) => {
    ev.preventDefault();
    ev.stopPropagation();
    const curKind = richEditor.getCurrentBlockKind();
    openDropdownMenu(
      dom.bubbleTurn,
      BLOCK_TURN_ITEMS.map((item) => ({
        label: item.label,
        icon: item.icon,
        hint: item.hint,
        active: item.kind === curKind,
        onSelect: () => {
          richEditor.turnBlockInto(item.kind);
          updateFloatingBars();
        }
      }))
    );
  });

  dom.bubbleBar.addEventListener("mousedown", (ev) => {
    const btn = ev.target.closest("button[data-cmd]");
    if (!btn) return;
    ev.preventDefault();
    richEditor.execCommand(btn.getAttribute("data-cmd"));
    updateFloatingBars();
    updateTopbarState();
  });

  dom.tableBar.addEventListener("mousedown", (ev) => {
    const btn = ev.target.closest("button[data-tcmd]");
    if (!btn) return;
    ev.preventDefault();
    richEditor.execTableCommand(btn.getAttribute("data-tcmd"));
    updateFloatingBars();
  });

  dom.popoverClose.addEventListener("click", closePopover);
  dom.popoverCancel.addEventListener("click", closePopover);
  dom.popoverApply.addEventListener("click", () => {
    if (state.popoverAction) state.popoverAction();
  });

  dom.lightboxClose.addEventListener("click", closeLightbox);
  dom.lightbox.querySelector(".zw-lightbox-backdrop").addEventListener("click", closeLightbox);

  dom.tierForceRich.addEventListener("click", () => applyEditorMode("rich", true));
  dom.tierDismiss.addEventListener("click", () => { dom.tierBanner.hidden = true; });

  const onScrollSettled = () => {
    state.isScrolling = false;
    if (state.scrollEndTimer) {
      clearTimeout(state.scrollEndTimer);
      state.scrollEndTimer = null;
    }
    if (state.mode === "rich") {
      updateFloatingBars();
      updateTocScrollSpy();
      updateScrollFooterPill();
      revealActiveTocItemIfPinned();
      saveScrollPosition();
    }
  };

  dom.scroll.addEventListener("scroll", () => {
    if (!state.isScrolling) {
      state.isScrolling = true;
      hidePathTooltip();
      if (!dom.bubbleBar.hidden) dom.bubbleBar.hidden = true;
      if (!dom.tableBar.hidden) dom.tableBar.hidden = true;
      if (state.blockHandle.menuOpen) closeBlockMenu();
      else if (!dom.blockGutter.hidden && !state.blockHandle.dragging) hideBlockGutter();
    }
    if (!state.scrollRaf) {
      state.scrollRaf = requestAnimationFrame(() => {
        state.scrollRaf = 0;
        if (state.mode === "rich") {
          updateScrollFooterPill();
          updateTocScrollSpy();
        }
      });
    }
    if (state.scrollEndTimer) clearTimeout(state.scrollEndTimer);
    state.scrollEndTimer = setTimeout(onScrollSettled, 120);
  }, { passive: true });
  dom.scroll.addEventListener("scrollend", onScrollSettled, { passive: true });
}

window.__zwNotesDispatch = function (rawPayload) {
  let msg = rawPayload;
  if (typeof rawPayload === "string") {
    try { msg = JSON.parse(rawPayload); } catch (_) { return; }
  }
  if (!msg || typeof msg !== "object") return;

  switch (msg.type) {
    case "workspace_state": {
      if (typeof msg.sidebar_only === "boolean") setSidebarOnlyMode(msg.sidebar_only);
      if (Array.isArray(msg.libraries)) {
        state.externalLibraries = msg.libraries
          .filter((l) => !l.virtual_kind)
          .map((l) => ({ id: l.id, name: l.name }));
      }
      sidebar.setWorkspace(msg);
      if (state.sidebarOnly) break;
      setFloatingMode(!!msg.floating, typeof msg.floating_sidebar_open === "boolean" ? msg.floating_sidebar_open : undefined);
      if (!state.sidebarUserSet && !state.floating && (state.compact || state.sidebarOverlay)) {
        setSidebarOpen(false, false);
      }
      if (!msg.active_note_key) {
        renderEmptyState(true, state.hasCompletedFirstLoad);
        state.hasCompletedFirstLoad = true;
      } else if (state.noteKey === msg.active_note_key && document.activeElement !== dom.docTitle && Array.isArray(msg.libraries)) {
        for (const lib of msg.libraries) {
          const hit = Array.isArray(lib.notes) && lib.notes.find((n) => `${lib.id}:${n.id}` === msg.active_note_key);
          if (hit && typeof hit.title === "string" && dom.docTitle.value !== hit.title) {
            dom.docTitle.value = hit.title;
            autoResizeTitle();
            break;
          }
        }
      }
      updateBreadcrumb();
      break;
    }
    case "search_results":
      sidebar.setSearchResults(msg.query || "", msg.hits || []);
      break;
    case "note_versions":
      renderNoteVersions(Array.isArray(msg.versions) ? msg.versions : []);
      break;
    case "note_version_preview":
      if (msg.version) showVersionPreview(msg.version);
      break;
    case "toast":
      showToast(msg.message || "", !!msg.is_error);
      break;
    case "save_status":
      updateSaveStatus(msg.status || "clean");
      break;
    case "external_conflict":
      if (dom.conflictBanner) {
        if (dom.conflictText && msg.message) dom.conflictText.textContent = msg.message;
        dom.conflictBanner.hidden = false;
      }
      break;
    case "external_conflict_clear":
      if (dom.conflictBanner) dom.conflictBanner.hidden = true;
      break;
    case "external_libraries":
      state.externalLibraries = Array.isArray(msg.libraries) ? msg.libraries : [];
      break;
    case "load_document":
      handleLoadDocument(msg);
      break;
    case "set_theme":
      document.documentElement.setAttribute("data-dark", msg.dark ? "true" : "false");
      if (typeof msg.surface_style === "string") {
        document.documentElement.setAttribute("data-surface-style", msg.surface_style);
      }
      if (typeof msg.increase_contrast === "boolean") {
        document.documentElement.setAttribute("data-contrast", msg.increase_contrast ? "high" : "normal");
      }
      if (typeof msg.compact === "boolean") {
        state.compact = msg.compact;
        dom.app.setAttribute("data-compact", msg.compact ? "true" : "false");
      }
      if (typeof msg.sidebar_only === "boolean") {
        setSidebarOnlyMode(msg.sidebar_only);
      }
      if (!state.sidebarOnly && typeof msg.floating === "boolean") {
        setFloatingMode(msg.floating, typeof msg.floating_sidebar_open === "boolean" ? msg.floating_sidebar_open : undefined);
      } else if (!state.sidebarOnly && typeof msg.dual_cards === "boolean") {
        dom.app.setAttribute("data-dual-cards", msg.dual_cards ? "true" : "false");
      }
      if (typeof msg.host_rail === "boolean") {
        dom.app.setAttribute("data-host-rail", msg.host_rail ? "true" : "false");
      }
      if (msg.vars && typeof msg.vars === "object") {
        const rootStyle = document.documentElement.style;
        const nextVars = new Map();
        for (const [k, v] of Object.entries(msg.vars)) {
          if (typeof k === "string" && k.startsWith("--zw-") && typeof v === "string") {
            if (state.appliedThemeVars.get(k) !== v) {
              rootStyle.setProperty(k, v);
            }
            nextVars.set(k, v);
          }
        }
        for (const prevKey of state.appliedThemeVars.keys()) {
          if (!nextVars.has(prevKey)) rootStyle.removeProperty(prevKey);
        }
        state.appliedThemeVars = nextVars;
      }
      if (typeof msg.page_width_mode === "string") {
        state.pageWidthMode = msg.page_width_mode;
        state.widePage = msg.page_width_mode === "wide" || msg.page_width_mode === "full";
        dom.app.setAttribute("data-wide", state.widePage ? "true" : "false");
      }
      if (typeof msg.heading_numbering === "boolean") {
        state.headingNumbering = msg.heading_numbering;
        dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
        renderTocRail();
        renderTocList();
      }
      if (typeof msg.toc_mode === "string" && state.docKind !== "scratchpad") {
        setTocMode(msg.toc_mode, false);
      }
      if (typeof msg.code_wrap === "boolean") {
        state.defaultCodeWrap = msg.code_wrap;
        dom.app.setAttribute("data-code-wrap", msg.code_wrap ? "true" : "false");
        richEditor.setDefaultCodeWrap(msg.code_wrap);
      }
      if (!state.firstPaintSent) {
        requestAnimationFrame(() => sendFirstPaintNow());
      }
      break;
    case "set_mode":
      if (typeof msg.read_only === "boolean" && msg.read_only !== state.readOnly) {
        state.readOnly = msg.read_only;
        dom.app.setAttribute("data-readonly", state.readOnly ? "true" : "false");
        richEditor.setReadOnly(state.readOnly);
        if (sourceEditorInstance) sourceEditorInstance.setReadOnly(state.readOnly);
      }
      if (typeof msg.heading_numbering === "boolean") {
        state.headingNumbering = msg.heading_numbering;
        dom.app.setAttribute("data-numbering", state.headingNumbering ? "true" : "false");
        renderTocRail();
        renderTocList();
      }
      if (typeof msg.compact === "boolean") {
        state.compact = msg.compact;
        dom.app.setAttribute("data-compact", state.compact ? "true" : "false");
      }
      if (typeof msg.mode === "string" && (msg.mode === "rich" || msg.mode === "source" || msg.mode === "reading")) {
        state.requestedMode = msg.mode;
        applyEditorMode(msg.mode, msg.mode === "rich");
      }
      updateTopbarState();
      break;
    case "exec_command":
      if (msg.command === "flush_now") {
        if (!state.sidebarOnly) flushShadowDraftNow();
      } else if (msg.command === "set_floating_sidebar_active") {
        setFloatingSidebarActive(msg.arg === "true");
      } else if (msg.command === "set_active_note_key") {
        sidebar.setActiveNoteKey(msg.arg || null);
      } else if (msg.command === "toggle_sidebar") {
        if (!state.floating && !state.sidebarOnly) setSidebarOpen(!state.sidebarOpen, true);
      } else if (msg.command === "select_all") {
        handleNotesSelectAll();
      } else if (msg.command === "undo" || msg.command === "redo") {
        const outcome = handleNotesHistory(msg.command);
        if (outcome === "native") {
          try { document.execCommand(msg.command); } catch (_) {}
        }
      } else if (!state.sidebarOnly) {
        if (state.mode === "source") getSourceEditor().execCommand(msg.command, msg.arg);
        else richEditor.execCommand(msg.command, msg.arg);
      }
      break;
    case "insert_image_asset":
      if (msg.doc_session_id === state.docSessionId || !msg.doc_session_id) {
        if (state.mode === "source") getSourceEditor().insertImageAsset(msg.alt || "图片", msg.relative_path || "");
        else richEditor.insertImageAsset(msg.alt || "图片", msg.relative_path || "");
        flushShadowDraftNow();
      }
      break;
    case "find":
      if (state.mode === "source") getSourceEditor().runFind(msg.query || "", !!msg.case_sensitive, msg.action || "update");
      else richEditor.runFind(msg.query || "", !!msg.case_sensitive, msg.action || "update");
      break;
    case "jump_to_heading":
      if (state.mode === "source") getSourceEditor().jumpToByteOffset(msg.byte_offset || 0);
      else richEditor.jumpToHeading(msg.block_index, msg.byte_offset);
      break;
    case "reveal_range":
      if (msg.note_key && msg.note_key !== state.noteKey) {
        state.pendingReveal = {
          note_key: msg.note_key,
          start_byte: msg.start_byte || 0,
          end_byte: msg.end_byte || 0,
          query: msg.query || ""
        };
      } else if (state.mode === "source") {
        getSourceEditor().revealByteRange(msg.start_byte || 0, msg.end_byte || 0, msg.query || "");
      } else {
        richEditor.revealByteRange(msg.start_byte || 0, msg.end_byte || 0, msg.query || "");
      }
      break;
  }
};

window.__zwNotesHandleHistory = handleNotesHistory;
window.__zwNotesHandleSelectAll = handleNotesSelectAll;

window.__zwNotesFocusEditor = function () {
  if (state.sidebarOnly) {
    if (sidebar.isSearchOpen() && dom.sidebarSearchInput) dom.sidebarSearchInput.focus();
    return;
  }
  if (!state.hasNote) return;
  if (state.mode === "source") getSourceEditor().focus();
  else richEditor.focus();
};

window.__zwNotesFlushSync = function () {
  const titlePayload = flushPendingTitleNow(true);
  if (state.syncTimer) {
    clearTimeout(state.syncTimer);
    state.syncTimer = null;
  }
  const events = [];
  if (titlePayload) events.push(titlePayload);
  if (state.hasUserMutation && !state.composing && state.editSeq !== state.lastSyncedEditSeq) {
    state.pendingFlush = false;
    const md = serializeDocument();
    state.lastSyncedEditSeq = state.editSeq;
    saveScrollPosition();
    events.push({
      type: "doc_mutated",
      doc_session_id: state.docSessionId,
      markdown: md,
      edit_seq: state.editSeq,
      insert_byte: getInsertByteOffset()
    });
  }
  state.dirtyNotified = false;
  if (events.length === 0) return null;
  updateSaveStatus("saved");
  return JSON.stringify(events.length === 1 ? events[0] : events);
};

window.__zwNotesSerializeForTest = serializeDocument;

initStaticIcons();
if (Number.isFinite(initialSidebarWidth)) applySidebarWidth(initialSidebarWidth);
setWidePage(initialWide);
updateResponsiveSidebarMode();
setSidebarOpen(state.sidebarOpen, false);
syncTocVisibility();
bindEvents();
renderEmptyState(true);
postHost({ type: "ready" });
postHost({ type: "request_workspace" });
setTimeout(sendFirstPaintNow, 180);
