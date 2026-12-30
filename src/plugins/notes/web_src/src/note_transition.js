const SVG_NS = "http://www.w3.org/2000/svg";

const EXIT_DURATION_MS = 140;
const ENTER_DURATION_MS = 220;
const ACCENT_DURATION_MS = 170;
const EXIT_OFFSET_PX = 4;
const ENTER_OFFSET_PX = 7;
const ACCENT_OFFSET_PX = 2;
const EXIT_EASING = "cubic-bezier(0.32, 0, 0.2, 1)";
const ENTER_EASING = "cubic-bezier(0.22, 1, 0.36, 1)";
const MAX_CLONED_BLOCKS = 64;
const MIN_GHOST_OPACITY = 0.08;

/**
 * Check whether the user prefers reduced motion.
 */
export function prefersReducedMotion(win = typeof window !== "undefined" ? window : null) {
  if (!win || typeof win.matchMedia !== "function") return false;
  try {
    return !!win.matchMedia("(prefers-reduced-motion: reduce)").matches;
  } catch (_) {
    return false;
  }
}

/**
 * Find the contiguous [first, last] index range of top-level blocks intersecting
 * [topBound, bottomBound] using binary search for O(log N + visible) performance.
 */
export function findVisibleBlockRange(children, topBound, bottomBound, maxBlocks = MAX_CLONED_BLOCKS) {
  const len = children ? children.length : 0;
  if (len === 0) return null;

  let lo = 0;
  let hi = len - 1;
  let first = len;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const rect = children[mid].getBoundingClientRect();
    if (rect.bottom > topBound) {
      first = mid;
      hi = mid - 1;
    } else {
      lo = mid + 1;
    }
  }
  if (first >= len) return null;

  let last = first - 1;
  const limit = Math.min(len, first + Math.max(1, maxBlocks));
  for (let i = first; i < limit; i++) {
    const rect = children[i].getBoundingClientRect();
    if (rect.top >= bottomBound) break;
    last = i;
  }
  if (last < first) return null;
  return { first, last };
}

/**
 * Strip HTML IDs, editability, and focusability from a cloned subtree while
 * preserving SVG marker/gradient IDs and syncing form control values.
 */
export function sanitizeGhostSubtree(cloneRoot, sourceRoot) {
  if (!cloneRoot) return cloneRoot;

  const sanitizeNode = (el) => {
    if (!el || el.nodeType !== 1) return;
    if (el.namespaceURI !== SVG_NS && el.hasAttribute("id")) {
      el.removeAttribute("id");
    }
    if (el.hasAttribute("contenteditable")) {
      el.removeAttribute("contenteditable");
    }
    if (el.hasAttribute("draggable")) {
      el.removeAttribute("draggable");
    }
    if (el.classList) {
      el.classList.remove("ProseMirror-selectednode", "zw-block-flash");
    }
    const tag = el.tagName ? el.tagName.toUpperCase() : "";
    if (tag === "BUTTON" || tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || tag === "A") {
      el.tabIndex = -1;
    }
  };

  sanitizeNode(cloneRoot);
  if (typeof cloneRoot.querySelectorAll === "function") {
    cloneRoot.querySelectorAll("*").forEach(sanitizeNode);
  }

  if (sourceRoot && typeof sourceRoot.querySelectorAll === "function" && typeof cloneRoot.querySelectorAll === "function") {
    const srcTextareas = sourceRoot.querySelectorAll("textarea");
    const dstTextareas = cloneRoot.querySelectorAll("textarea");
    for (let i = 0; i < Math.min(srcTextareas.length, dstTextareas.length); i++) {
      dstTextareas[i].value = srcTextareas[i].value;
      dstTextareas[i].readOnly = true;
      if (srcTextareas[i].style && srcTextareas[i].style.height) {
        dstTextareas[i].style.height = srcTextareas[i].style.height;
      }
    }
    const srcChecks = sourceRoot.querySelectorAll('input[type="checkbox"]');
    const dstChecks = cloneRoot.querySelectorAll('input[type="checkbox"]');
    for (let i = 0; i < Math.min(srcChecks.length, dstChecks.length); i++) {
      dstChecks[i].checked = !!srcChecks[i].checked;
      dstChecks[i].disabled = true;
    }
  }

  return cloneRoot;
}

function readOpacity(el, win) {
  if (!el) return 1;
  try {
    const cs = win && typeof win.getComputedStyle === "function" ? win.getComputedStyle(el) : null;
    if (cs && cs.opacity !== "" && cs.opacity != null) {
      const parsed = parseFloat(cs.opacity);
      if (Number.isFinite(parsed)) return Math.max(0, Math.min(1, parsed));
    }
  } catch (_) {}
  return 1;
}

/**
 * Controller for smooth, interruptible compositor-only transitions when
 * switching notes in the right editor pane.
 */
export function createNoteTransition(els, opts = {}) {
  const win = opts.window || (typeof window !== "undefined" ? window : null);
  const doc = opts.document || (typeof document !== "undefined" ? document : null);
  let generation = 0;
  let activeGhost = null;
  let activeAnimations = [];
  let activeWillChange = [];

  function clearWillChange() {
    for (const el of activeWillChange) {
      if (el && el.style) el.style.willChange = "";
    }
    activeWillChange = [];
  }

  function cancel() {
    generation += 1;
    const anims = activeAnimations;
    activeAnimations = [];
    for (const anim of anims) {
      try { anim.cancel(); } catch (_) {}
    }
    if (activeGhost) {
      try { activeGhost.remove(); } catch (_) {}
      activeGhost = null;
    }
    clearWillChange();
  }

  function resolveLiveSurface(mode, hasNote) {
    if (!hasNote) return els.emptyState || null;
    return mode === "source" ? (els.sourceHost || els.sourceWrap || null) : (els.docStage || els.scroll || null);
  }

  /**
   * Capture a viewport-culled ghost snapshot of the currently visible content
   * right before the live DOM is replaced with the next note.
   */
  function captureSnapshot({ mode, hasNote }) {
    if (!doc || !els.editorPane || prefersReducedMotion(win)) {
      cancel();
      return null;
    }
    if (typeof els.editorPane.getBoundingClientRect !== "function") {
      cancel();
      return null;
    }

    const liveSurface = resolveLiveSurface(mode, hasNote);
    const startOpacity = readOpacity(liveSurface, win);
    if (startOpacity < MIN_GHOST_OPACITY) {
      cancel();
      return { ghost: null, startOpacity: 0, syncScroll: null };
    }

    const paneRect = els.editorPane.getBoundingClientRect();
    if (!paneRect || paneRect.width <= 0 || paneRect.height <= 0) {
      cancel();
      return null;
    }

    const ghost = doc.createElement("div");
    ghost.className = "zw-switch-ghost";
    ghost.setAttribute("aria-hidden", "true");
    let hasContent = false;
    let syncScroll = null;

    if (!hasNote) {
      if (els.emptyState && !els.emptyState.hidden) {
        const er = els.emptyState.getBoundingClientRect();
        const clone = sanitizeGhostSubtree(els.emptyState.cloneNode(true), els.emptyState);
        clone.hidden = false;
        clone.style.position = "absolute";
        clone.style.left = `${er.left - paneRect.left}px`;
        clone.style.top = `${er.top - paneRect.top}px`;
        clone.style.width = `${er.width}px`;
        clone.style.height = `${er.height}px`;
        ghost.appendChild(clone);
        hasContent = true;
      }
    } else if (mode === "source") {
      if (els.sourceHost && els.sourceWrap && !els.sourceWrap.hidden) {
        const hostRect = els.sourceHost.getBoundingClientRect();
        const liveScroller = els.sourceHost.querySelector ? els.sourceHost.querySelector(".cm-scroller") : null;
        const scrollTop = liveScroller ? liveScroller.scrollTop : 0;
        const scrollLeft = liveScroller ? liveScroller.scrollLeft : 0;
        const clone = sanitizeGhostSubtree(els.sourceHost.cloneNode(true), els.sourceHost);
        clone.classList.add("zw-switch-ghost-source");
        clone.style.position = "absolute";
        clone.style.left = `${hostRect.left - paneRect.left}px`;
        clone.style.top = `${hostRect.top - paneRect.top}px`;
        clone.style.width = `${hostRect.width}px`;
        clone.style.height = `${hostRect.height}px`;
        ghost.appendChild(clone);
        hasContent = true;
        if (liveScroller) {
          syncScroll = () => {
            const ghostScroller = clone.querySelector ? clone.querySelector(".cm-scroller") : null;
            if (ghostScroller) {
              ghostScroller.scrollTop = scrollTop;
              ghostScroller.scrollLeft = scrollLeft;
            }
          };
        }
      }
    } else if (els.scroll && !els.scroll.hidden) {
      const scrollRect = els.scroll.getBoundingClientRect();
      const visTop = scrollRect.top - 40;
      const visBottom = scrollRect.bottom + 40;

      if (els.docHeader) {
        const hdrRect = els.docHeader.getBoundingClientRect();
        if (hdrRect.height > 0 && hdrRect.bottom >= visTop && hdrRect.top <= visBottom) {
          const hdrClone = sanitizeGhostSubtree(els.docHeader.cloneNode(true), els.docHeader);
          hdrClone.style.position = "absolute";
          hdrClone.style.left = `${hdrRect.left - paneRect.left}px`;
          hdrClone.style.top = `${hdrRect.top - paneRect.top}px`;
          hdrClone.style.width = `${hdrRect.width}px`;
          hdrClone.style.margin = "0";
          hdrClone.style.maxWidth = "none";
          ghost.appendChild(hdrClone);
          hasContent = true;
        }
      }

      const pm = els.richRoot && els.richRoot.querySelector ? els.richRoot.querySelector(".ProseMirror") : null;
      if (pm && pm.children && pm.children.length > 0) {
        const range = findVisibleBlockRange(pm.children, visTop, visBottom);
        if (range) {
          const pmRect = pm.getBoundingClientRect();
          const firstRect = pm.children[range.first].getBoundingClientRect();
          const richWrap = doc.createElement("div");
          richWrap.className = "zw-rich-root zw-switch-ghost-rich";
          richWrap.style.position = "absolute";
          richWrap.style.left = `${pmRect.left - paneRect.left}px`;
          richWrap.style.top = `${firstRect.top - paneRect.top}px`;
          richWrap.style.width = `${pmRect.width}px`;
          richWrap.style.margin = "0";
          richWrap.style.maxWidth = "none";
          richWrap.style.minHeight = "0";

          const pmClone = doc.createElement("div");
          pmClone.className = "ProseMirror";
          pmClone.style.minHeight = "0";
          pmClone.style.display = "flow-root";

          for (let i = range.first; i <= range.last; i++) {
            const srcChild = pm.children[i];
            const childClone = sanitizeGhostSubtree(srcChild.cloneNode(true), srcChild);
            if (i === range.first) {
              childClone.style.marginTop = "0";
            }
            pmClone.appendChild(childClone);
          }
          richWrap.appendChild(pmClone);
          ghost.appendChild(richWrap);
          hasContent = true;
        }
      }
    }

    // Now that we measured the live visual coordinates, clear any prior transition.
    cancel();
    if (!hasContent) return { ghost: null, startOpacity: 0, syncScroll: null };
    return { ghost, startOpacity, syncScroll };
  }

  /**
   * Run the synchronized outgoing ghost fade and incoming content glide.
   */
  function commit(snapshot, { mode, hasNote, direction = 1, animateBreadcrumb = true, animateTocRail = false, animateTocList = false } = {}) {
    if (prefersReducedMotion(win)) {
      cancel();
      return false;
    }

    const dir = direction < 0 ? -1 : 1;
    const target = resolveLiveSurface(mode, hasNote);
    if (!target || typeof target.animate !== "function") {
      cancel();
      return false;
    }

    const gen = ++generation;
    const anims = [];
    const trackAnim = (anim, onDone) => {
      const cleanup = () => {
        if (onDone) onDone();
        if (gen === generation) {
          activeAnimations = activeAnimations.filter((a) => a !== anim);
        }
      };
      anim.onfinish = cleanup;
      anim.oncancel = cleanup;
      anims.push(anim);
    };

    if (snapshot && snapshot.ghost && els.editorPane) {
      const ghost = snapshot.ghost;
      activeGhost = ghost;
      ghost.style.willChange = "opacity, transform";
      els.editorPane.appendChild(ghost);
      if (typeof snapshot.syncScroll === "function") {
        snapshot.syncScroll();
      }
      const exitDuration = Math.max(90, Math.round(EXIT_DURATION_MS * Math.max(0.65, snapshot.startOpacity)));
      const ghostAnim = ghost.animate(
        [
          { opacity: snapshot.startOpacity, transform: "translate3d(0, 0, 0)" },
          { opacity: 0, transform: `translate3d(0, ${-dir * EXIT_OFFSET_PX}px, 0)` }
        ],
        {
          duration: exitDuration,
          easing: EXIT_EASING,
          fill: "forwards"
        }
      );
      trackAnim(ghostAnim, () => {
        if (activeGhost === ghost) activeGhost = null;
        try { ghost.remove(); } catch (_) {}
      });
    }

    target.style.willChange = "opacity, transform";
    activeWillChange.push(target);
    const enterAnim = target.animate(
      [
        { opacity: 0, transform: `translate3d(0, ${dir * ENTER_OFFSET_PX}px, 0)` },
        { opacity: 1, transform: "translate3d(0, 0, 0)" }
      ],
      {
        duration: ENTER_DURATION_MS,
        easing: ENTER_EASING
      }
    );
    trackAnim(enterAnim, () => {
      if (gen === generation) clearWillChange();
    });

    if (animateBreadcrumb && els.breadcrumb && typeof els.breadcrumb.animate === "function" && els.breadcrumb.childElementCount > 0) {
      const bcAnim = els.breadcrumb.animate(
        [
          { opacity: 0.35, transform: `translate3d(0, ${dir * ACCENT_OFFSET_PX}px, 0)` },
          { opacity: 1, transform: "translate3d(0, 0, 0)" }
        ],
        {
          duration: ACCENT_DURATION_MS,
          easing: ENTER_EASING
        }
      );
      trackAnim(bcAnim);
    }

    if (animateTocRail && els.tocRail && !els.tocRail.hidden && typeof els.tocRail.animate === "function") {
      const railAnim = els.tocRail.animate(
        [
          { opacity: 0 },
          { opacity: 1 }
        ],
        {
          duration: ACCENT_DURATION_MS,
          easing: ENTER_EASING
        }
      );
      trackAnim(railAnim);
    }

    if (animateTocList && els.tocList && els.toc && !els.toc.hidden && typeof els.tocList.animate === "function") {
      const tocAnim = els.tocList.animate(
        [
          { opacity: 0.35, transform: `translate3d(0, ${dir * ACCENT_OFFSET_PX}px, 0)` },
          { opacity: 1, transform: "translate3d(0, 0, 0)" }
        ],
        {
          duration: ACCENT_DURATION_MS,
          easing: ENTER_EASING
        }
      );
      trackAnim(tocAnim);
    }

    activeAnimations = anims;
    return true;
  }

  return {
    captureSnapshot,
    commit,
    cancel,
    isActive: () => activeAnimations.length > 0 || activeGhost !== null
  };
}
