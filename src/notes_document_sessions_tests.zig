const std = @import("std");
const identity = @import("host/identity.zig");
const documents = @import("plugins/notes/document_sessions.zig");
const Store = @import("plugins/notes/store.zig").Store;

const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectStrings = std.testing.expectEqualStrings;
const first: identity.SessionHandle = .{ .session_id = @fromBackingInt(1) };
const second: identity.SessionHandle = .{ .session_id = @fromBackingInt(2) };

test "notes assistant commits refresh clean retained sessions without replacing their lease" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library = try store.createLibrary("工作");
    _ = try store.changeLibrary(library, 1, .{ .ai_writable = true });
    const created = try store.createAssistantNote(library, null, .{ .title = "原文", .body_md = "abcdef" }, null);
    const lease = (try sessions.open(created.key, first)).lease;
    const prior = try sessions.snapshot(lease);
    try sessions.setSelection(prior.stamp, .{ .anchor = 4, .head = 6 });
    const updated = try store.updateAssistantNote(created.key, created.revision, .{ .title = "更新标题", .body_md = "甲乙" }, null);
    try expect(try sessions.refreshCommitted(lease));
    const fresh = try sessions.snapshot(lease);
    try expectEqual(lease, fresh.stamp.lease);
    try expectEqual(updated.revision, fresh.stamp.base_revision);
    try expect(fresh.body_generation > prior.body_generation);
    try expectStrings("更新标题", fresh.title);
    try expectStrings("甲乙", fresh.body_md);
    try expectEqual(documents.Selection{ .anchor = 3, .head = 6 }, fresh.selection);
    try expect(!fresh.dirty and !fresh.can_undo);
    try expectError(error.StaleEdit, sessions.edit(prior.stamp, .{ .title = "旧回调", .body_md = "旧正文" }));
    try expect(!try sessions.refreshCommitted(lease));

    try sessions.setPreedit(fresh.stamp, .{ .start = 0, .end = 0 }, "组字", .caret(6));
    const latest = try store.updateAssistantNote(created.key, updated.revision, .{ .title = "再次更新", .body_md = "新正文" }, null);
    try expect(!try sessions.refreshCommitted(lease));
    try expectStrings("组字", (try sessions.preedit(fresh.stamp)).?.text);
    try sessions.cancelPreedit(fresh.stamp);
    try expectEqual(lease, (try sessions.open(created.key, first)).lease);
    const reopened = try sessions.snapshot(lease);
    try expectEqual(latest.revision, reopened.stamp.base_revision);
    try expectStrings("新正文", reopened.body_md);
}

test "notes assistant refresh keeps a dirty local draft and rejects its stale save" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library = try store.createLibrary("工作");
    _ = try store.changeLibrary(library, 1, .{ .ai_writable = true });
    const created = try store.createAssistantNote(library, null, .{ .title = "笔记", .body_md = "原文" }, null);
    const lease = (try sessions.open(created.key, first)).lease;
    try sessions.edit((try sessions.state(lease)).stamp, .{ .title = "本地草稿", .body_md = "尚未保存的内容" });
    _ = try store.updateAssistantNote(created.key, created.revision, .{ .title = "AI 更新", .body_md = "已经保存的新内容" }, null);
    try expect(!try sessions.refreshCommitted(lease));
    try expectEqual(lease, (try sessions.open(created.key, first)).lease);
    try expectError(error.RevisionChanged, sessions.flush(lease));
    const preserved = try sessions.snapshot(lease);
    try expect(preserved.dirty);
    try expectEqual(created.revision, preserved.stamp.base_revision);
    try expectStrings("本地草稿", preserved.title);
    try expectStrings("尚未保存的内容", preserved.body_md);
    const saved = try store.loadNote(a, created.key, .active);
    defer saved.deinit();
    try expectStrings("已经保存的新内容", saved.value.body_md);
}

fn failReplace(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
    return error.AccessDenied;
}

test "notes document leases are shared by one owner and fenced after release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library = try store.createLibrary("工作");
    const key = try store.createNote(library, null, "运维");
    const lease = (try sessions.open(key, first)).lease;
    try expectEqual(lease, (try sessions.open(key, first)).lease);
    try expectEqual(first, (try sessions.open(key, second)).occupied);
    const stamp = (try sessions.snapshot(lease)).stamp;
    try sessions.edit(stamp, .{ .title = " 运维 ", .body_md = "私有草稿" });
    try expectError(error.StaleEdit, sessions.edit(stamp, .{ .title = "运维", .body_md = "过时回调" }));
    try expectStrings("运维", (try sessions.snapshot(lease)).title);
    const committed = try store.loadNote(a, key, .active);
    defer committed.deinit();
    try expectStrings("", committed.value.body_md);

    try sessions.releaseOwner(first);
    try expect(sessions.ownerFor(key) == null);
    try expectError(error.StaleLease, sessions.snapshot(lease));
    const replacement = (try sessions.open(key, second)).lease;
    try expect(replacement.epoch != lease.epoch);
    try expectError(error.StaleLease, sessions.edit(stamp, .{ .title = "运维", .body_md = "过时回调" }));
    const fresh = try sessions.snapshot(replacement);
    try expectStrings("私有草稿", fresh.body_md);
    try expect(!fresh.dirty);
    try sessions.release(replacement);
}

test "notes document save receipt keeps edits made during the worker save" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("目录"), null, "笔记");
    const lease = (try sessions.open(key, first)).lease;
    const initial = try sessions.snapshot(lease);
    try sessions.edit(initial.stamp, .{ .title = "笔记", .body_md = "第一版" });
    var packet = (try sessions.beginSave(lease, .save)).?;
    defer packet.deinit(a);
    const queued = try sessions.snapshot(lease);
    try expectEqual(.save, queued.saving.?);
    try expectError(error.SaveInProgress, sessions.releaseOwner(first));
    try sessions.edit(queued.stamp, .{ .title = "笔记", .body_md = "第二版" });
    const Worker = struct {
        fn run(commit: documents.Commit, repo: *Store, result: *documents.Receipt) void {
            result.* = commit.run(repo);
        }
    };
    var receipt: documents.Receipt = undefined;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ packet, &store, &receipt });
    worker.join();
    try sessions.finishSave(receipt);
    try expectError(error.StaleSave, sessions.finishSave(receipt));
    const first_commit = try store.loadNote(a, key, .active);
    defer first_commit.deinit();
    try expectStrings("第一版", first_commit.value.body_md);
    const newer = try sessions.snapshot(lease);
    try expect(newer.dirty);
    try expectEqual(first_commit.value.revision, newer.stamp.base_revision);
    try expectStrings("第二版", newer.body_md);
    try sessions.flushOwner(first);
    const second_commit = try store.loadNote(a, key, .active);
    defer second_commit.deinit();
    try expectStrings("第二版", second_commit.value.body_md);
    try expect(!(try sessions.snapshot(lease)).dirty);
}

test "notes document autosave debounces landed edits and retains failures for retry" {
    const Clock = struct {
        threadlocal var elapsed: i96 = 0;

        fn now(raw: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            return if (clock == .awake) .fromNanoseconds(elapsed) else io.vtable.now(raw, clock);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var timed_io = io.vtable.*;
    timed_io.now = Clock.now;
    store.io.vtable = &timed_io;
    Clock.elapsed = 0;
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("目录"), null, "笔记");
    const lease = (try sessions.open(key, first)).lease;
    const delay = documents.Sessions.save_delay_ns;
    try sessions.edit((try sessions.snapshot(lease)).stamp, .{ .title = "笔记", .body_md = "一" });
    Clock.elapsed = delay - 1;
    try expect((try sessions.beginDueSave(first)) == null);
    try sessions.edit((try sessions.snapshot(lease)).stamp, .{ .title = "笔记", .body_md = "二" });
    Clock.elapsed = 2 * delay - 2;
    try expect((try sessions.beginDueSave(first)) == null);
    Clock.elapsed += 1;
    try expect((try sessions.beginDueSave(second)) == null);
    var packet = (try sessions.beginDueSave(first)).?;
    defer packet.deinit(a);
    try expectError(error.AccessDenied, sessions.finishSave(packet.failed(error.AccessDenied)));
    Clock.elapsed += delay;
    try expect((try sessions.beginDueSave(first)) == null);
    try expect((try sessions.snapshot(lease)).dirty);
    try sessions.flush(lease);
    const committed = try store.loadNote(a, key, .active);
    defer committed.deinit();
    try expectStrings("二", committed.value.body_md);
}

test "notes document lock commits all text or keeps the editable draft and gates close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("目录"), null, "旧标题");
    const lease = (try sessions.open(key, first)).lease;
    try sessions.edit((try sessions.snapshot(lease)).stamp, .{ .title = "新标题", .body_md = "完整正文" });
    const dirty = try sessions.snapshot(lease);

    var fault = io.vtable.*;
    fault.dirRename = failReplace;
    store.io.vtable = &fault;
    var attempt = (try sessions.beginSave(lease, .lock)).?;
    defer attempt.deinit(a);
    try expectError(error.SaveInProgress, sessions.edit(dirty.stamp, .{ .title = "新标题", .body_md = "暂缓编辑" }));
    try expect(!(try sessions.snapshot(lease)).read_only);
    try expectError(error.AccessDenied, sessions.finishSave(attempt.run(&store)));
    try expectError(error.AccessDenied, sessions.releaseOwner(first));
    const retained = try sessions.snapshot(lease);
    try expect(retained.dirty and !retained.read_only);
    try expectEqual(error.AccessDenied, retained.save_error.?);
    try expectStrings("完整正文", retained.body_md);
    const prior = try store.loadNote(a, key, .active);
    defer prior.deinit();
    try expectStrings("旧标题", prior.value.title);
    try expect(!prior.value.read_only);
    try expectEqual(first, (try sessions.open(key, second)).occupied);

    store.io = io;
    try sessions.setReadOnly(lease, true);
    const locked = try sessions.snapshot(lease);
    try expect(locked.read_only and !locked.dirty and locked.save_error == null);
    try expectError(error.ReadOnly, sessions.edit(locked.stamp, .{ .title = "新标题", .body_md = "只读" }));
    try expectError(error.ReadOnly, sessions.move(locked.stamp, null));
    try expectError(error.ReadOnly, sessions.delete(locked.stamp));
    const saved = try store.loadNote(a, key, .active);
    defer saved.deinit();
    try expectEqual(locked.stamp.base_revision, saved.value.revision);
    try expectStrings("完整正文", saved.value.body_md);
    try expect(saved.value.read_only);

    store.io.vtable = &fault;
    try expectError(error.AccessDenied, sessions.setReadOnly(lease, false));
    try expect((try sessions.snapshot(lease)).read_only);
    store.io = io;
    try sessions.setReadOnly(lease, false);
    try expectError(error.StaleEdit, sessions.edit(dirty.stamp, .{ .title = "新标题", .body_md = "过期" }));
    try sessions.release(lease);
}

test "notes document imports keep virtual anchors and reject stale completions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("目录"), null, "笔记");
    const lease = (try sessions.open(key, first)).lease;
    try sessions.edit((try sessions.snapshot(lease)).stamp, .{ .title = "笔记", .body_md = "甲乙丙" });
    const stamp = (try sessions.snapshot(lease)).stamp;
    try expectError(error.InvalidRange, sessions.beginImport(stamp, .{ .start = 1, .end = 3 }));
    const ticket = try sessions.beginImport(stamp, .{ .start = 3, .end = 6 });
    try expectError(error.ImportInProgress, sessions.setReadOnly(lease, true));
    try expectError(error.ImportInProgress, sessions.release(lease));
    try sessions.edit(stamp, .{ .title = "笔记", .body_md = "前甲乙丙" });
    const anchored = try sessions.snapshot(lease);
    try expectEqual(documents.Range{ .start = 6, .end = 9 }, anchored.pending_import.?);
    try expectStrings("前甲乙丙", anchored.body_md);
    const link = "![图片](assets/0000000000000000000000000000000000000000000000000000000000000000.png)";
    try sessions.completeImport(ticket, link);
    try expectStrings("前甲" ++ link ++ "丙", (try sessions.snapshot(lease)).body_md);
    try expectError(error.StaleImport, sessions.completeImport(ticket, link));

    const snapshot = try sessions.snapshot(lease);
    const crossing = try sessions.beginImport(snapshot.stamp, .{ .start = 3, .end = 6 });
    try sessions.edit(snapshot.stamp, .{ .title = "笔记", .body_md = "前丁" ++ link ++ "丙" });
    try expectError(error.StaleImport, sessions.completeImport(crossing, link));
    const updated = try sessions.snapshot(lease);
    const cancelled = try sessions.beginImport(updated.stamp, .{ .start = 0, .end = 0 });
    try sessions.cancelImport(cancelled);
    try sessions.setReadOnly(lease, true);
    const persisted = try store.loadNote(a, key, .active);
    defer persisted.deinit();
    try expectStrings("前丁" ++ link ++ "丙", persisted.value.body_md);
    try expect(persisted.value.read_only);
}

test "notes document moves and deletes require the current editable lease" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library = try store.createLibrary("目录");
    const folder = try store.createFolder(library, null, "项目", 1);
    const key = try store.createNote(library, null, "笔记");
    const lease = (try sessions.open(key, first)).lease;
    const initial = (try sessions.snapshot(lease)).stamp;
    try sessions.edit(initial, .{ .title = "笔记", .body_md = "保留" });
    try expectError(error.StaleEdit, sessions.move(initial, folder));
    try sessions.move((try sessions.snapshot(lease)).stamp, folder);
    const moved = try sessions.snapshot(lease);
    try expect(folder.eql(moved.folder_id.?));
    try expectStrings("保留", moved.body_md);
    try sessions.delete(moved.stamp);
    try expectError(error.StaleLease, sessions.snapshot(lease));
    try expectError(error.Unavailable, sessions.open(key, second));
    const deleted = try store.loadNote(a, key, .include_deleted);
    defer deleted.deinit();
    try expect(deleted.value.deleted_at != null);
    try expectStrings("保留", deleted.value.body_md);
}

test "notes document undo crosses blocks and image insertions without crossing leases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library = try store.createLibrary("目录");
    const key = try store.createNote(library, null, "笔记");
    const other_key = try store.createNote(library, null, "其他笔记");
    const lease = (try sessions.open(key, first)).lease;
    const other = (try sessions.open(other_key, first)).lease;

    const initial = try sessions.snapshot(lease);
    const two_blocks = "上段\n\n下段";
    try sessions.edit(initial.stamp, .{ .title = "笔记", .body_md = two_blocks });
    const before_edit = try sessions.snapshot(lease);
    try expect(before_edit.can_undo);

    const edited_blocks = "上段\n\n下段已编辑";
    try sessions.edit(before_edit.stamp, .{ .title = "笔记", .body_md = edited_blocks });
    const edited = try sessions.snapshot(lease);
    const history = (try sessions.previewHistory(edited.stamp, false)).?;
    try expectEqual(@as(usize, 1), history.count());
    try expectEqual(documents.Range{ .start = two_blocks.len, .end = edited_blocks.len }, history.replacement(0).range);
    const ticket = try sessions.beginImport(edited.stamp, .{ .start = edited_blocks.len, .end = edited_blocks.len });
    const image = "\n\n![图](assets/example.png)";
    try sessions.completeImport(ticket, image);
    const inserted = try sessions.snapshot(lease);
    try expect(inserted.can_undo and !inserted.can_redo);
    try expect(!(try sessions.undo((try sessions.snapshot(other)).stamp)));
    try expect(try sessions.undo(inserted.stamp));
    const no_image = try sessions.snapshot(lease);
    try expectStrings(edited_blocks, no_image.body_md);
    try expect(no_image.can_redo);
    try expect(try sessions.undo(no_image.stamp));
    const previous = try sessions.snapshot(lease);
    try expectStrings(two_blocks, previous.body_md);

    try sessions.setReadOnly(lease, true);
    const locked = try sessions.snapshot(lease);
    try expect(!locked.can_redo);
    try expectError(error.ReadOnly, sessions.redo(locked.stamp));
    try sessions.setReadOnly(lease, false);
    try expect(try sessions.redo((try sessions.snapshot(lease)).stamp));
    const redone = try sessions.snapshot(lease);
    try expectStrings(edited_blocks, redone.body_md);
    try expect(try sessions.redo(redone.stamp));
    try expectStrings(edited_blocks ++ image, (try sessions.snapshot(lease)).body_md);
    try sessions.releaseOwner(first);
    const reopened = (try sessions.open(key, second)).lease;
    const stored = try sessions.snapshot(reopened);
    try expectStrings(edited_blocks ++ image, stored.body_md);
    try expect(!stored.can_undo and !stored.can_redo);
}

test "notes document protects an active draft when deleting an ancestor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const library_id = try store.createLibrary("目录");
    const ancestor = try store.createFolder(library_id, null, "项目", 1);
    const descendant = try store.createFolder(library_id, ancestor, "运维", 2);
    const sibling = try store.createFolder(library_id, null, "其他项目", 3);
    const key = try store.createNote(library_id, descendant, "笔记");
    const lease = (try sessions.open(key, first)).lease;
    try sessions.edit((try sessions.snapshot(lease)).stamp, .{ .title = "笔记", .body_md = "草稿" });
    const library = try store.loadLibrary(a, library_id, .active);
    defer library.deinit();
    try expectError(error.DocumentInUse, sessions.requireUnleasedSubtree(library.value, ancestor));
    try expectError(error.DocumentInUse, sessions.requireUnleasedSubtree(library.value, descendant));
    try expectError(error.DocumentInUse, sessions.requireUnleasedSubtree(library.value, null));
    try sessions.requireUnleasedSubtree(library.value, sibling);
    try sessions.releaseOwner(first);
    try sessions.requireUnleasedSubtree(library.value, ancestor);
}

test "notes document typed deltas and marked input respect the lease, durable save, lock and private undo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("测试"), null, "个人笔记");
    const lease = (try sessions.open(key, first)).lease;
    const original = "A🙂B";
    try sessions.edit((try sessions.state(lease)).stamp, .{ .title = "个人笔记", .body_md = original });
    try sessions.flush(lease);
    const base = try sessions.state(lease);
    const backward = documents.Selection{ .anchor = "A🙂".len, .head = 1 };
    const r = backward.ordered();
    try sessions.setSelection(base.stamp, backward);
    try sessions.setPreedit(base.stamp, r, "ni", .caret(2));
    try sessions.setPreedit(base.stamp, r, "拟", .caret(3));
    try expectStrings("拟", (try sessions.preedit(base.stamp)).?.text);
    try expectEqual(base.stamp, (try sessions.state(lease)).stamp);
    try expect(!(try sessions.state(lease)).dirty);
    try expect((try sessions.beginSave(lease, .save)) == null);
    try expectError(error.InputComposition, sessions.beginSave(lease, .lock));
    try expectError(error.InputComposition, sessions.undo(base.stamp));
    try expectError(error.InputComposition, sessions.beginImport(base.stamp, r));
    try expectError(error.InputComposition, sessions.release(lease));
    try expectError(error.InputComposition, sessions.releaseOwner(first));
    const durable = try store.loadNote(a, key, .active);
    defer durable.deinit();
    try expectStrings(original, durable.value.body_md);
    try expectError(error.InvalidSelection, sessions.commitPreedit(base.stamp, "你好", .caret(2)));
    try expectEqual(base.stamp, (try sessions.state(lease)).stamp);
    try expectStrings("拟", (try sessions.preedit(base.stamp)).?.text);
    const change = try sessions.commitPreedit(base.stamp, "你好", .caret("A你好".len));
    const changed = try sessions.state(lease);
    try expectEqual(base.body_generation + 1, change.after.revision);
    try expectEqual(change.after.revision, changed.body_generation);
    try expectError(error.StaleEdit, sessions.readRange(base.stamp, r));
    try expect((try sessions.readRange(changed.stamp, .{ .start = 0, .end = changed.body_len })).eql("A你好B"));
    try expect((try sessions.preedit(changed.stamp)) == null);
    try expect(try sessions.undo(changed.stamp));
    const back = try sessions.state(lease);
    try expectEqual(backward, back.selection);
    try expect((try sessions.readRange(back.stamp, .{ .start = 0, .end = back.body_len })).eql(original));
    try sessions.setReadOnly(lease, true);
    const locked = try sessions.state(lease);
    try sessions.setSelection(locked.stamp, .caret(1));
    try expectError(error.ReadOnly, sessions.replaceBody(locked.stamp, .{ .range = r, .text = "x" }, .caret(0), .caret(0)));
    try expectError(error.ReadOnly, sessions.setPreedit(locked.stamp, r, "x", .caret(1)));
}
test "notes document disjoint tool edits rebase pending image anchors and share one undo with keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("图库"), null, "图片");
    const lease = (try sessions.open(key, first)).lease;
    const draft = "aaBBccDDzz";
    try sessions.edit((try sessions.state(lease)).stamp, .{ .title = "图片", .body_md = draft });
    const initial = try sessions.state(lease);
    const ticket = try sessions.beginImport(initial.stamp, .{ .start = 4, .end = 6 });
    _ = try sessions.replaceBodyBatch(initial.stamp, &.{ .{ .range = .{ .start = 0, .end = 2 }, .text = "prefix-" }, .{ .range = .{ .start = 8, .end = 10 }, .text = "end" } }, .caret(0), .caret(0));
    const changed = try sessions.state(lease);
    try expectEqual(documents.Range{ .start = 9, .end = 11 }, changed.pending_import.?);
    try expectError(error.ImportInProgress, sessions.previewHistory(changed.stamp, false));
    try sessions.editTitle(changed.stamp, "图片完成后保存");
    const renamed = try sessions.state(lease);
    try expectEqual(changed.body_generation, renamed.body_generation);
    try expectEqual(changed.pending_import, renamed.pending_import);
    const mark = "![图](assets/a.png)";
    const sel = documents.Selection{ .anchor = 11, .head = 9 };
    const c = try sessions.completeImportWithSelection(ticket, mark, sel, .caret(9 + mark.len));
    const landed = try sessions.state(lease);
    try expectEqual(c.after.revision, landed.body_generation);
    try expect((try sessions.readRange(landed.stamp, .{ .start = 0, .end = landed.body_len })).eql("prefix-BB" ++ mark ++ "DDend"));
    try expectError(error.StaleImport, sessions.completeImport(ticket, mark));
    try expect(try sessions.undo(landed.stamp));
    var previous = try sessions.state(lease);
    try expectEqual(sel, previous.selection);
    try expect((try sessions.readRange(previous.stamp, .{ .start = 0, .end = previous.body_len })).eql("prefix-BBccDDend"));
    try expect(try sessions.undo(previous.stamp));
    previous = try sessions.state(lease);
    try expect((try sessions.readRange(previous.stamp, .{ .start = 0, .end = previous.body_len })).eql(draft));
}
test "notes document status queries and autosave serialize only on explicit boundaries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    var sessions = documents.Sessions.init(a, &store);
    defer sessions.deinit();
    const key = try store.createNote(try store.createLibrary("性能"), null, "编辑");
    const lease = (try sessions.open(key, first)).lease;
    const src = try a.alloc(u8, 64 * 1024);
    defer a.free(src);
    @memset(src, 'a');
    try sessions.edit((try sessions.state(lease)).stamp, .{ .title = "编辑", .body_md = src });
    const first_at = src.len / 2;
    _ = try sessions.replaceBody((try sessions.state(lease)).stamp, .{ .range = .{ .start = first_at, .end = first_at }, .text = "x" }, .caret(first_at), .caret(first_at + 1));
    const base = try sessions.bodyMetrics(lease);
    for (0..256) |i| {
        const at = first_at + 1 + i;
        const st = try sessions.state(lease);
        _ = try sessions.replaceBody(st.stamp, .{ .range = .{ .start = at, .end = at }, .text = "n" }, .caret(at), .caret(at + 1));
        _ = try sessions.state(lease);
    }
    try sessions.flush(lease);
    const final = try sessions.bodyMetrics(lease);
    try expectEqual(base.text_bytes_moved, final.text_bytes_moved);
    try expectEqual(base.linear_read_moves, final.linear_read_moves);
    try expectEqual(base.snapshot_calls, final.snapshot_calls);
    const stored = try store.loadNote(a, key, .active);
    defer stored.deinit();
    try expectEqual(src.len + 257, stored.value.body_md.len);
    try expectEqual('x', stored.value.body_md[first_at]);
    const full = try sessions.snapshot(lease);
    try expectStrings(stored.value.body_md, full.body_md);
    const linear = try sessions.bodyMetrics(lease);
    try expectEqual(final.linear_read_moves + 1, linear.linear_read_moves);
    _ = try sessions.snapshot(lease);
    try expectEqual(linear.linear_read_moves, (try sessions.bodyMetrics(lease)).linear_read_moves);
}

test "notes document atomic whole-draft publication keeps title, undo, import and save state on every OOM" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(a, io, tmp.dir);
    defer store.deinit();
    const key = try store.createNote(try store.createLibrary("数据库"), null, "原题");
    const lines: [120][7]u8 = @splat("draft\r\n".*);
    var hits: usize = 0;
    var completed = false;
    for (0..20) |cut| {
        var faults = std.testing.FailingAllocator.init(a, .{});
        var sessions = documents.Sessions.init(faults.allocator(), &store);
        defer sessions.deinit();
        const lease = (try sessions.open(key, first)).lease;
        const initial = try sessions.state(lease);
        const ticket = try sessions.beginImport(initial.stamp, .{ .start = 0, .end = 0 });
        const before = try sessions.state(lease);
        faults.fail_index = faults.alloc_index + cut;
        sessions.edit(before.stamp, .{ .title = "改题", .body_md = std.mem.asBytes(&lines) }) catch |err| {
            try expectEqual(error.OutOfMemory, err);
            faults.fail_index = std.math.maxInt(usize);
            hits += 1;
            const kept = try sessions.state(lease);
            try expectEqual(before.stamp, kept.stamp);
            try expectEqual(before.body_generation, kept.body_generation);
            try expectEqual(before.pending_import, kept.pending_import);
            try expectStrings("原题", kept.title);
            try expectEqual(@as(usize, 0), kept.body_len);
            try expect(!kept.can_undo and !kept.can_redo);
            try sessions.cancelImport(ticket);
            try expect(!(try sessions.state(lease)).dirty);
            continue;
        };
        faults.fail_index = std.math.maxInt(usize);
        const after = try sessions.state(lease);
        try expectStrings("改题", after.title);
        try expectEqual(lines.len * lines[0].len, after.body_len);
        try expectEqual(before.body_generation + 1, after.body_generation);
        completed = true;
        break;
    }
    try expect(completed and hits >= 5);
}
