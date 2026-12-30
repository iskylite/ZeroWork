import { iconSvg } from "./icons.js";

export function computeTreeStructureKey(ws, collapsedSet) {
  const libs = (ws && ws.libraries) || [];
  const parts = [];
  for (let i = 0; i < libs.length; i++) {
    const lib = libs[i];
    parts.push(
      "L",
      lib.id || "",
      lib.name || "",
      lib.virtual_kind || "",
      lib.ai_readable ? "1" : "0",
      lib.ai_writable ? "1" : "0"
    );
    const folders = lib.folders || [];
    for (let j = 0; j < folders.length; j++) {
      const f = folders[j];
      parts.push("F", f.id || "", f.parent_id || "", f.name || "", String(f.depth || 0));
    }
    const notes = lib.notes || [];
    for (let k = 0; k < notes.length; k++) {
      const n = notes[k];
      parts.push(
        "N",
        n.id || "",
        n.folder_id || "",
        n.title || "",
        n.read_only ? "1" : "0",
        n.file_path || "",
        n.missing ? "1" : "0"
      );
    }
  }
  if (collapsedSet && collapsedSet.size > 0) {
    parts.push("C", ...Array.from(collapsedSet).sort());
  }
  return parts.join("\u001f");
}

function isLocalFilesLib(lib) {
  return !!lib && lib.virtual_kind === "local_files";
}

/**
 * Complete Web-owned multi-level Notes sidebar:
 * - Recursive library -> nested folders (up to max_folder_depth) -> notes
 * - Capped indentation so deep hierarchies stay readable
 * - Expand/collapse persistence
 * - Drag-and-drop reordering/reparenting of folders & notes with cycle/depth guards
 * - Inline debounced full-text search via host RPC
 */
export function createSidebar(els, callbacks = {}) {
  let workspace = {
    max_folder_depth: 8,
    floating: false,
    active_note_key: null,
    libraries: []
  };
  const collapsed = new Set();
  const noteRowsByKey = new Map();
  let lastStructureKey = null;
  let searchOpen = false;
  let searchTimer = null;
  let lastQuery = "";
  let dragItem = null; // { kind: "folder"|"note", library_id, id }

  function clearDropHighlights() {
    els.tree.querySelectorAll(".zw-tree-drop-target").forEach((el) => {
      el.classList.remove("zw-tree-drop-target");
    });
  }

  function isDescendantFolder(lib, ancestorId, targetId) {
    if (!ancestorId || !targetId) return false;
    if (ancestorId === targetId) return true;
    const byId = new Map(lib.folders.map((f) => [f.id, f]));
    let cur = targetId;
    let guard = 0;
    while (cur && guard < 32) {
      if (cur === ancestorId) return true;
      const entry = byId.get(cur);
      if (!entry) return false;
      cur = entry.parent_id;
      guard += 1;
    }
    return false;
  }

  function folderSubtreeHeight(lib, rootId, depthSeen = 0) {
    if (depthSeen >= 16) return 0;
    let best = 0;
    for (const f of lib.folders) {
      if (f.parent_id === rootId) {
        const h = 1 + folderSubtreeHeight(lib, f.id, depthSeen + 1);
        if (h > best) best = h;
      }
    }
    return best;
  }

  function canDropInto(drag, lib, targetFolderId) {
    if (!drag || isLocalFilesLib(lib) || drag.library_id !== lib.id) return false;
    if (drag.kind === "note") return true;
    if (drag.kind === "folder") {
      if (isDescendantFolder(lib, drag.id, targetFolderId)) return false;
      const targetDepth = targetFolderId
        ? ((lib.folders.find((f) => f.id === targetFolderId)?.depth) || 1)
        : 0;
      const height = folderSubtreeHeight(lib, drag.id, 0);
      return targetDepth + 1 + height <= (workspace.max_folder_depth || 8);
    }
    return false;
  }

  function attachDropZone(rowEl, lib, targetFolderId) {
    rowEl.addEventListener("dragover", (e) => {
      if (!canDropInto(dragItem, lib, targetFolderId)) return;
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
      clearDropHighlights();
      rowEl.classList.add("zw-tree-drop-target");
    });
    rowEl.addEventListener("dragleave", () => {
      rowEl.classList.remove("zw-tree-drop-target");
    });
    rowEl.addEventListener("drop", (e) => {
      e.preventDefault();
      clearDropHighlights();
      if (!canDropInto(dragItem, lib, targetFolderId)) return;
      if (dragItem.kind === "note" && callbacks.onMoveNote) {
        callbacks.onMoveNote(lib.id, dragItem.id, targetFolderId);
      } else if (dragItem.kind === "folder" && callbacks.onMoveFolder) {
        callbacks.onMoveFolder(lib.id, dragItem.id, targetFolderId);
      }
      dragItem = null;
    });
  }

  function makeIconBtn(label, iconName, onClick) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "zw-tree-action";
    btn.title = label;
    btn.setAttribute("aria-label", label);
    btn.innerHTML = iconSvg(iconName, 13);
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      onClick(btn);
    });
    return btn;
  }

  function renderNoteRow(lib, note, depth) {
    const row = document.createElement("div");
    const isLocal = isLocalFilesLib(lib);
    const noteKey = `${lib.id}:${note.id}`;
    const active = workspace.active_note_key === noteKey;
    row.className = "zw-tree-row zw-tree-note" + (isLocal ? " zw-tree-local-note" : "");
    row.setAttribute("data-note-key", noteKey);
    row.setAttribute("data-active", active ? "true" : "false");
    if (note.file_path) {
      row.setAttribute("data-file-path", note.file_path);
      row.title = note.file_path;
    }
    row.style.paddingLeft = `${Math.min(depth, 6) * 14 + 8}px`;
    row.draggable = !isLocal;
    noteRowsByKey.set(noteKey, row);

    if (!isLocal) {
      row.addEventListener("dragstart", (e) => {
        dragItem = { kind: "note", library_id: lib.id, id: note.id };
        row.classList.add("zw-tree-dragging");
        if (e.dataTransfer) {
          e.dataTransfer.effectAllowed = "move";
          e.dataTransfer.setData("text/plain", noteKey);
        }
      });
      row.addEventListener("dragend", () => {
        dragItem = null;
        row.classList.remove("zw-tree-dragging");
        clearDropHighlights();
      });
    }

    if (note.file_path && callbacks.onShowPathTooltip) {
      row.addEventListener("mouseenter", () => {
        callbacks.onShowPathTooltip(row, note.file_path);
      });
      row.addEventListener("mouseleave", () => {
        if (callbacks.onHidePathTooltip) callbacks.onHidePathTooltip();
      });
    }

    const icon = document.createElement("span");
    icon.className = "zw-tree-icon zw-tree-icon-md";
    icon.innerHTML = iconSvg("markdown", 15);
    row.appendChild(icon);

    const label = document.createElement("span");
    label.className = "zw-tree-label";
    label.textContent = note.title || "无标题笔记";
    row.appendChild(label);

    if (note.missing) {
      const missBadge = document.createElement("span");
      missBadge.className = "zw-tree-missing";
      missBadge.textContent = "缺失";
      missBadge.title = "磁盘上的原文件不存在或无法访问";
      row.appendChild(missBadge);
    } else if (note.read_only) {
      const lockBadge = document.createElement("span");
      lockBadge.className = "zw-tree-lock";
      lockBadge.title = "只读";
      lockBadge.innerHTML = iconSvg("lock", 11);
      row.appendChild(lockBadge);
    }

    const buildMenuInfo = () => ({
      kind: isLocal ? "local_note" : "note",
      library_id: lib.id,
      note_id: note.id,
      title: note.title || "无标题笔记",
      file_path: note.file_path || "",
      read_only: !!note.read_only,
      missing: !!note.missing
    });

    const actions = document.createElement("div");
    actions.className = "zw-tree-actions";
    actions.appendChild(
      makeIconBtn("更多操作", "more", (anchor) => {
        if (callbacks.onOpenTreeMenu) {
          callbacks.onOpenTreeMenu(anchor, buildMenuInfo());
        }
      })
    );
    row.appendChild(actions);

    row.addEventListener("contextmenu", (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (callbacks.onHidePathTooltip) callbacks.onHidePathTooltip();
      if (callbacks.onOpenTreeMenu) {
        callbacks.onOpenTreeMenu({ x: e.clientX, y: e.clientY }, buildMenuInfo());
      }
    });

    row.addEventListener("click", () => {
      if (callbacks.onHidePathTooltip) callbacks.onHidePathTooltip();
      if (callbacks.onSelectNote) callbacks.onSelectNote(lib.id, note.id);
    });
    return row;
  }

  function renderFolderBranch(parentEl, lib, folder, depth, foldersByParent, notesByFolder) {
    const branchKey = `f:${lib.id}:${folder.id}`;
    const isCollapsed = collapsed.has(branchKey);

    const row = document.createElement("div");
    row.className = "zw-tree-row zw-tree-folder";
    row.style.paddingLeft = `${Math.max(0, Math.min(depth, 6) - 1) * 14 + 2}px`;
    row.draggable = true;

    row.addEventListener("dragstart", (e) => {
      dragItem = { kind: "folder", library_id: lib.id, id: folder.id };
      row.classList.add("zw-tree-dragging");
      if (e.dataTransfer) {
        e.dataTransfer.effectAllowed = "move";
        e.dataTransfer.setData("text/plain", folder.id);
      }
    });
    row.addEventListener("dragend", () => {
      dragItem = null;
      row.classList.remove("zw-tree-dragging");
      clearDropHighlights();
    });
    attachDropZone(row, lib, folder.id);

    const caret = document.createElement("span");
    caret.className = "zw-tree-caret";
    caret.innerHTML = iconSvg(isCollapsed ? "chevronRight" : "chevronDown", 11);
    row.appendChild(caret);

    const fIcon = document.createElement("span");
    fIcon.className = "zw-tree-icon zw-tree-icon-folder";
    fIcon.innerHTML = iconSvg("folder", 13);
    row.appendChild(fIcon);

    const label = document.createElement("span");
    label.className = "zw-tree-label";
    label.textContent = folder.name;
    row.appendChild(label);

    const actions = document.createElement("div");
    actions.className = "zw-tree-actions";
    const maxDepth = workspace.max_folder_depth || 8;
    if ((folder.depth || depth) < maxDepth) {
      actions.appendChild(
        makeIconBtn("新建子目录", "folderPlus", () => {
          if (callbacks.onCreateFolder) callbacks.onCreateFolder(lib.id, folder.id);
        })
      );
    }
    actions.appendChild(
      makeIconBtn("新建笔记", "plus", () => {
        if (callbacks.onCreateNote) callbacks.onCreateNote(lib.id, folder.id);
      })
    );
    const buildFolderInfo = () => ({
      kind: "folder",
      library_id: lib.id,
      folder_id: folder.id,
      name: folder.name,
      depth: folder.depth || depth,
      max_depth: maxDepth
    });
    actions.appendChild(
      makeIconBtn("更多操作", "more", (anchor) => {
        if (callbacks.onOpenTreeMenu) {
          callbacks.onOpenTreeMenu(anchor, buildFolderInfo());
        }
      })
    );
    row.appendChild(actions);

    row.addEventListener("contextmenu", (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (callbacks.onOpenTreeMenu) {
        callbacks.onOpenTreeMenu({ x: e.clientX, y: e.clientY }, buildFolderInfo());
      }
    });

    row.addEventListener("click", () => {
      if (collapsed.has(branchKey)) collapsed.delete(branchKey);
      else collapsed.add(branchKey);
      renderTree();
    });
    parentEl.appendChild(row);

    if (!isCollapsed) {
      const childFolders = foldersByParent.get(folder.id) || [];
      const childNotes = notesByFolder.get(folder.id) || [];
      for (const cf of childFolders) {
        renderFolderBranch(parentEl, lib, cf, depth + 1, foldersByParent, notesByFolder);
      }
      for (const cn of childNotes) {
        parentEl.appendChild(renderNoteRow(lib, cn, depth + 1));
      }
    }
  }

  function syncActiveRow(nextActiveKey) {
    const prevKey = workspace.active_note_key || null;
    const targetKey = nextActiveKey || null;
    workspace.active_note_key = targetKey;
    if (prevKey && prevKey !== targetKey) {
      const prevRow = noteRowsByKey.get(prevKey);
      if (prevRow) prevRow.setAttribute("data-active", "false");
    }
    for (const [key, row] of noteRowsByKey.entries()) {
      const shouldBeActive = key === targetKey;
      const isActive = row.getAttribute("data-active") === "true";
      if (isActive !== shouldBeActive) {
        row.setAttribute("data-active", shouldBeActive ? "true" : "false");
      }
    }
  }

  function renderTree() {
    const prevScrollTop = els.tree.scrollTop || 0;
    els.tree.innerHTML = "";
    noteRowsByKey.clear();
    lastStructureKey = computeTreeStructureKey(workspace, collapsed);
    const libs = workspace.libraries || [];
    if (libs.length === 0) {
      const empty = document.createElement("div");
      empty.className = "zw-tree-empty";
      empty.textContent = "暂无笔记库，点击右上角 ＋ 新建";
      els.tree.appendChild(empty);
      return;
    }

    for (let li = 0; li < libs.length; li++) {
      const lib = libs[li];
      const isLocal = isLocalFilesLib(lib);
      const branchKey = `l:${lib.id}`;
      const isCollapsed = collapsed.has(branchKey);

      const libGroup = document.createElement("div");
      libGroup.className = "zw-tree-group" + (isLocal ? " zw-tree-group-local" : "");
      if (!isLocal) {
        libGroup.setAttribute("data-group-color", String(li % 8));
      }

      const libRow = document.createElement("div");
      libRow.className = "zw-tree-row zw-tree-library" + (isLocal ? " zw-tree-local-library" : "");
      if (!isLocal) attachDropZone(libRow, lib, null);

      const caret = document.createElement("span");
      caret.className = "zw-tree-caret";
      caret.innerHTML = iconSvg(isCollapsed ? "chevronRight" : "chevronDown", 13);
      libRow.appendChild(caret);

      if (isLocal) {
        const localIcon = document.createElement("span");
        localIcon.className = "zw-tree-icon zw-tree-icon-local-lib";
        localIcon.innerHTML = iconSvg("folder", 13);
        libRow.appendChild(localIcon);
      }

      const label = document.createElement("span");
      label.className = "zw-tree-label";
      label.textContent = lib.name;
      libRow.appendChild(label);

      const noteCount = (lib.notes || []).length;
      const countBadge = document.createElement("span");
      countBadge.className = "zw-tree-count";
      countBadge.textContent = String(noteCount);
      libRow.appendChild(countBadge);

      const buildLibInfo = () => ({
        kind: isLocal ? "local_library" : "library",
        library_id: lib.id,
        name: lib.name,
        ai_readable: !!lib.ai_readable,
        ai_writable: !!lib.ai_writable,
        note_count: noteCount
      });

      const actions = document.createElement("div");
      actions.className = "zw-tree-actions";
      if (!isLocal) {
        actions.appendChild(
          makeIconBtn("新建目录", "folderPlus", () => {
            if (callbacks.onCreateFolder) callbacks.onCreateFolder(lib.id, null);
          })
        );
        actions.appendChild(
          makeIconBtn("新建笔记", "plus", () => {
            if (callbacks.onCreateNote) callbacks.onCreateNote(lib.id, null);
          })
        );
      }
      actions.appendChild(
        makeIconBtn("更多操作", "more", (anchor) => {
          if (callbacks.onOpenTreeMenu) {
            callbacks.onOpenTreeMenu(anchor, buildLibInfo());
          }
        })
      );
      libRow.appendChild(actions);

      libRow.addEventListener("contextmenu", (e) => {
        e.preventDefault();
        e.stopPropagation();
        if (callbacks.onOpenTreeMenu) {
          callbacks.onOpenTreeMenu({ x: e.clientX, y: e.clientY }, buildLibInfo());
        }
      });

      libRow.addEventListener("click", () => {
        if (collapsed.has(branchKey)) collapsed.delete(branchKey);
        else collapsed.add(branchKey);
        renderTree();
      });
      libGroup.appendChild(libRow);

      if (!isCollapsed) {
        const foldersByParent = new Map();
        const rootFolders = [];
        for (const f of lib.folders || []) {
          if (!f.parent_id) {
            rootFolders.push(f);
          } else {
            let list = foldersByParent.get(f.parent_id);
            if (!list) {
              list = [];
              foldersByParent.set(f.parent_id, list);
            }
            list.push(f);
          }
        }
        const notesByFolder = new Map();
        const rootNotes = [];
        for (const n of lib.notes || []) {
          if (!n.folder_id) {
            rootNotes.push(n);
          } else {
            let list = notesByFolder.get(n.folder_id);
            if (!list) {
              list = [];
              notesByFolder.set(n.folder_id, list);
            }
            list.push(n);
          }
        }
        if (rootFolders.length > 0 || rootNotes.length > 0) {
          const childrenWrap = document.createElement("div");
          childrenWrap.className = "zw-tree-children";
          for (const f of rootFolders) {
            renderFolderBranch(childrenWrap, lib, f, 1, foldersByParent, notesByFolder);
          }
          for (const n of rootNotes) {
            childrenWrap.appendChild(renderNoteRow(lib, n, 0));
          }
          libGroup.appendChild(childrenWrap);
        } else if (isLocal) {
          const emptyHint = document.createElement("div");
          emptyHint.className = "zw-tree-empty-inline";
          emptyHint.textContent = "通过 ZeroWork 打开的 Markdown 将显示在此处";
          libGroup.appendChild(emptyHint);
        }
      }
      els.tree.appendChild(libGroup);
    }
    if (prevScrollTop > 0) {
      els.tree.scrollTop = prevScrollTop;
    }
  }

  function renderSearchResults(query, hits) {
    els.searchResults.innerHTML = "";
    if (!query || !query.trim()) {
      els.searchResults.hidden = true;
      return;
    }
    els.searchResults.hidden = false;
    if (!hits || hits.length === 0) {
      const empty = document.createElement("div");
      empty.className = "zw-tree-empty";
      empty.textContent = "未找到匹配笔记";
      els.searchResults.appendChild(empty);
      return;
    }
    for (const hit of hits) {
      const item = document.createElement("button");
      item.type = "button";
      item.className = "zw-search-hit";
      const t = document.createElement("div");
      t.className = "zw-search-hit-title";
      t.textContent = hit.title || "无标题笔记";
      const ex = document.createElement("div");
      ex.className = "zw-search-hit-excerpt";
      ex.textContent = hit.excerpt || "";
      item.appendChild(t);
      if (ex.textContent) item.appendChild(ex);
      item.addEventListener("click", () => {
        if (callbacks.onOpenSearchHit) {
          callbacks.onOpenSearchHit(hit.library_id, hit.note_id, hit.start_byte || 0, hit.end_byte || 0, query);
        }
      });
      els.searchResults.appendChild(item);
    }
  }

  function setSearchOpen(open) {
    searchOpen = !!open;
    els.searchWrap.hidden = !searchOpen;
    if (searchOpen) {
      els.searchInput.focus();
      els.searchInput.select();
    } else {
      els.searchInput.value = "";
      lastQuery = "";
      els.searchResults.hidden = true;
      els.tree.hidden = false;
    }
  }

  els.searchInput.addEventListener("input", () => {
    const q = els.searchInput.value || "";
    lastQuery = q;
    if (searchTimer) clearTimeout(searchTimer);
    if (!q.trim()) {
      els.searchResults.hidden = true;
      els.tree.hidden = false;
      return;
    }
    els.tree.hidden = true;
    searchTimer = setTimeout(() => {
      searchTimer = null;
      if (callbacks.onSearch) callbacks.onSearch(q);
    }, 150);
  });

  els.searchInput.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      e.preventDefault();
      setSearchOpen(false);
    }
  });

  els.searchToggleBtn.addEventListener("click", () => setSearchOpen(!searchOpen));
  els.addLibBtn.addEventListener("click", () => {
    if (callbacks.onCreateLibrary) callbacks.onCreateLibrary();
  });

  function findNoteInWorkspace(noteKey) {
    if (!noteKey) return null;
    const sep = noteKey.indexOf(":");
    if (sep <= 0) return null;
    const lid = noteKey.slice(0, sep);
    const nid = noteKey.slice(sep + 1);
    const lib = (workspace.libraries || []).find((l) => l.id === lid);
    if (!lib) return null;
    const note = (lib.notes || []).find((n) => n.id === nid);
    return note ? { lib, note } : null;
  }

  function getNoteDirection(fromKey, toKey) {
    if (!fromKey || !toKey || fromKey === toKey) return 1;
    const fromRow = noteRowsByKey.get(fromKey);
    const toRow = noteRowsByKey.get(toKey);
    if (
      fromRow &&
      toRow &&
      typeof fromRow.getBoundingClientRect === "function" &&
      typeof toRow.getBoundingClientRect === "function"
    ) {
      const fromRect = fromRow.getBoundingClientRect();
      const toRect = toRow.getBoundingClientRect();
      if (fromRect.height > 0 && toRect.height > 0 && Math.abs(toRect.top - fromRect.top) > 0.5) {
        return toRect.top < fromRect.top ? -1 : 1;
      }
    }
    let fromIdx = -1;
    let toIdx = -1;
    let idx = 0;
    for (const lib of workspace.libraries || []) {
      for (const n of lib.notes || []) {
        const k = `${lib.id}:${n.id}`;
        if (k === fromKey) fromIdx = idx;
        if (k === toKey) toIdx = idx;
        idx += 1;
      }
    }
    if (fromIdx >= 0 && toIdx >= 0 && fromIdx !== toIdx) {
      return toIdx < fromIdx ? -1 : 1;
    }
    return 1;
  }

  return {
    setWorkspace(next) {
      const incoming = next || workspace;
      const nextStructureKey = computeTreeStructureKey(incoming, collapsed);
      workspace = incoming;
      if (lastStructureKey !== null && lastStructureKey === nextStructureKey && els.tree.childElementCount > 0) {
        syncActiveRow(workspace.active_note_key);
        return;
      }
      renderTree();
    },
    getWorkspace() {
      return workspace;
    },
    setActiveNoteKey(noteKey) {
      syncActiveRow(noteKey);
    },
    hasNoteKey(noteKey) {
      return noteRowsByKey.has(noteKey) || !!findNoteInWorkspace(noteKey);
    },
    syncNoteMeta(noteKey, patch = {}) {
      const hit = findNoteInWorkspace(noteKey);
      if (!hit) return false;
      let needsRebuild = false;
      if (typeof patch.title === "string" && hit.note.title !== patch.title) {
        hit.note.title = patch.title;
        const row = noteRowsByKey.get(noteKey);
        const label = row && row.querySelector ? row.querySelector(".zw-tree-label") : null;
        if (label) label.textContent = patch.title || "无标题笔记";
      }
      if (typeof patch.read_only === "boolean" && !!hit.note.read_only !== patch.read_only) {
        hit.note.read_only = patch.read_only;
        needsRebuild = true;
      }
      if (needsRebuild) {
        renderTree();
      } else {
        lastStructureKey = computeTreeStructureKey(workspace, collapsed);
      }
      return true;
    },
    getNoteDirection,
    setSearchResults(query, hits) {
      if (query !== lastQuery && !searchOpen) return;
      renderSearchResults(query, hits);
    },
    setSearchOpen,
    isSearchOpen: () => searchOpen,
    revealFolder(libraryId, folderId) {
      if (!libraryId) return;
      collapsed.delete(`l:${libraryId}`);
      if (folderId) {
        const lib = (workspace.libraries || []).find((l) => l.id === libraryId);
        if (lib && lib.folders) {
          const byId = new Map(lib.folders.map((f) => [f.id, f]));
          let cur = folderId;
          let guard = 0;
          while (cur && guard < 32) {
            collapsed.delete(`f:${libraryId}:${cur}`);
            const entry = byId.get(cur);
            cur = entry ? entry.parent_id : null;
            guard += 1;
          }
        }
      }
      if (searchOpen) setSearchOpen(false);
      renderTree();
    }
  };
}
