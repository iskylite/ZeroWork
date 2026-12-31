/**
 * Native Note smoke and lifecycle checks. Build with -Dtest-mode=true, then:
 * node e2e/notes_editor_native.ts [core|save|float|panel|pinyin-stage|pinyin|input-gate|table|table-pending|wide|paste|compose|formula|inline|inline-crlf|plain-crlf|structure|typing|mermaid]
 *
 * Every mode starts a background-owned fixture. Only pinyin (explicit consent,
 * physical Dock click) can present its window. No installed app, system
 * clipboard, model, or Keychain is touched.
 * Synthetic type/preedit/commit are not a test of an installed input method.
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { copyFile, mkdtemp, mkdir, open, readFile, readdir, realpath, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const mode = process.argv[2] ?? 'core';
assert(['core', 'save', 'float', 'panel', 'pinyin-stage', 'pinyin', 'input-gate', 'table', 'table-pending', 'wide', 'paste', 'compose', 'formula', 'inline', 'inline-crlf', 'plain-crlf', 'structure', 'typing', 'mermaid', 'code-blocks'].includes(mode), 'unknown native Notes test case');
const pinyinFixture = mode === 'pinyin' || mode === 'pinyin-stage';
if (mode==='pinyin') assert.equal(process.env.ZW_NOTES_FOREGROUND_CONSENT, 'pinyin-click-only', 'get approval for a user-clicked test window; never activate programmatically');
const prefix = resolve(process.env.ZW_NOTES_TEST_PREFIX ?? 'zig-out');
assert(!process.env.ZENIT_E2E_HTTP_JOB_ID, 'Native Notes must use their own local file RPC, not an inherited HTTP worker');
const editorId = 'notes.editor.active';
const libraryName = '原生编辑测试库';
const noteName = '原生笔记验收';
const richText = '# 中文标题\n\n这是 **原生** 笔记🙂。\n\n目标 ABCDEF';
const tableText = '| 项目 | 值 |\n| --- | --- |\n| 左一 | 第二列 |\n| 左二 | 第四格 |\n';
const isShown = (node: any) => node?.rect?.w > 0 && node.rect.h > 0 && node.visible !== false &&
  !node.hidden && (node.effective_opacity ?? node.opacity ?? 1) > 0;
function nodes(value: any): any[] {
  if (Array.isArray(value)) return value.flatMap(nodes);
  if (!value || typeof value !== 'object') return [];
  const descendants = value.children ?? value.root ?? value.tree ?? value.nodes ?? [];
  return [value, ...nodes(descendants)];
}
const nodeText = (value: any) => nodes(value).map(item => item.text ?? '').join('');
const bytes = Buffer.byteLength;
const byteRange = (text: string, term: string) => {
  const index = text.indexOf(term);
  assert(index >= 0);
  const start = bytes(text.slice(0, index));
  return [start, start + bytes(term)] as const;
};
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-notes-native-')));
const data = join(root, 'data');
const shell = join(root, 'shell');
const systemDriver = join(root, 'notes-system-driver');
let testExecutable = join(prefix, 'bin/zerowork');
let formerFront: {front:number;frontWindow:number}|undefined;
async function makeInputBundle() {
  const bundle = join(root,'NoteInputAcceptance.app'), contents=join(bundle,'Contents');
  await mkdir(join(contents,'MacOS'),{recursive:true,mode:0o700});
  const info = '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>' +
    '<key>CFBundleExecutable</key><string>zerowork</string><key>CFBundleIdentifier</key><string>dev.zerowork.notes.input-acceptance</string>' +
    '<key>CFBundleName</key><string>ZeroWork Note IME Test</string><key>CFBundleDisplayName</key><string>ZeroWork Note IME Test</string><key>CFBundlePackageType</key><string>APPL</string>' +
    '<key>CFBundleVersion</key><string>1</string></dict></plist>';
  await writeFile(join(contents,'Info.plist'),info,{mode:0o600});
  const copy=join(contents,'MacOS','zerowork');
  await copyFile(testExecutable,copy);
  // An ad-hoc signature only on our own copy. No identity, login key, install
  // or global registration. The normal app's bundle identifier is never used.
  execFileSync('/usr/bin/codesign',['--force','--sign','-','--timestamp=none',bundle],{stdio:'pipe'});
  execFileSync('/usr/bin/codesign',['--verify','--strict',bundle],{stdio:'pipe'});
  testExecutable=copy;
}
const fixtureHome = { HOME: root, CFFIXED_USER_HOME: root };
let processState: { child: ChildProcess; exit: Promise<void> } | undefined;
let phase = 'prepare fixture';
let log = '';
let inputObservations = '';

async function verifyNativeHomeBeforeLaunch() {
  const actual = execFileSync('/usr/bin/osascript', [
    '-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())',
  ], { encoding: 'utf8', env: { ...process.env, ...fixtureHome }, timeout: 5000 });
  const normalized = actual.trim();
  // Foundation may spell macOS temporary paths without the /private alias.
  assert(normalized === root || '/private' + normalized === root,
    'Foundation must select this fixture home before the test app is launched');
  assert.equal(await realpath(normalized), root, 'Foundation and the test runner must resolve the same fixture home');
}

async function assertIsolatedUpdater() {
  // The native updater uses Foundation's home independently of ZEROWORK_DATA_DIR.
  // Inspect only our private scope to prove the redirect and check for any feed request.
  const state = join(root, 'Library', 'Application Support', 'com.zerowork.updater');
  const scopes = (await readdir(state, { withFileTypes: true })).filter(item => item.isDirectory());
  assert.equal(scopes.length, 1, 'native updater must initialize only this fixture home');
  await assert.rejects(stat(join(state, scopes[0].name, 'check.json')), { code: 'ENOENT' }, 'fixture must not check the update feed');
}

async function launch(label: string) {
  const rpc = join(root, 'rpc-' + label);
  await mkdir(rpc, { mode: 0o700 });
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  log = '';
  let privateClipboardReady = false, nativeLineTail = '';
  const child = spawn(testExecutable, [], {
    cwd: root,
    env: {
      ...process.env,
      ...fixtureHome,
      ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0',
      ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: mode === 'pinyin' ? '0' : '1',
      ZW_TEST_NOTES_PINYIN: mode === 'pinyin' ? 'manual-click' : mode === 'pinyin-stage' ? 'manual-stage' : mode === 'input-gate' ? 'gate-check' : '',
      ZENIT_E2E_ISOLATE_KEYBOARD: pinyinFixture || mode === 'input-gate' ? '0' : process.env.ZENIT_E2E_ISOLATE_KEYBOARD ?? '',
      ZENIT_INPUT_DEBUG: '',
      ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', ZW_TEST_NOTES_CLIPBOARD: mode === 'paste' || mode === 'code-blocks' ? 'rich-table' : '',
      ZW_TEST_NOTES_PANEL: mode === 'panel' ? 'background' : '',
      OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '',
      ZDOTDIR: shell,
    },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  child.stderr?.on('data', chunk => {
    log = (log + String(chunk)).slice(-6500);
    if (pinyinFixture || mode === 'input-gate') {
      const lines=(nativeLineTail+String(chunk)).split('\n'); nativeLineTail=lines.pop() ?? '';
      for (const line of lines) if (line.startsWith('ZW_NOTE_IME_')) inputObservations+=line+'\n';
    }
    privateClipboardReady ||= log.includes('ZW_TEST_NOTES_CLIPBOARD_PRIVATE');
  });
  const exit = new Promise<void>((finish, reject) => {
    child.once('close', finish);
    child.once('error', reject);
  });
  // Initial startup diagnostics are handled by the readiness check below.
  void exit.catch(() => {});
  processState = { child, exit };
  await h.waitForServerReady(30000);
  const owner = JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8'));
  assert.equal(Number(owner.pid), child.pid, 'must drive only the owned test process');
  await assertIsolatedUpdater();
  // Old/uninstrumented builds must never reach a paste shortcut.
  if (mode === 'paste' || mode === 'code-blocks') await h.waitFor(async () => privateClipboardReady || null, 5000);
  if (mode === 'panel') await h.waitFor(async () => log.includes('ZW_NOTE_PANEL_SCOPED') || null, 5000);
  assert((await h.resizeWindow(1440, 900)).ok);
}

async function exists(id: string) {
  return (await h.query(id)).some(isShown);
}
async function visible(id: string, timeout = 10000) {
  return h.waitFor(async () => (await h.query(id)).find(isShown) ?? null, timeout);
}
async function click(id: string) {
  phase = 'click ' + id;
  const node = await visible(id);
  assert((await h.clickAt(node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2)).ok, id);
}
async function press(key: string, mods?: { cmd?: boolean; shift?: boolean; alt?: boolean }) {
  assert((await h.key(key, mods)).ok, key);
}
async function type(text: string) {
  assert((await h.type_(text)).ok);
}
async function editor(text: string) {
  const node = await visible(editorId);
  const input = await h.waitFor(async () => {
    const actual = await h.inputState(editorId);
    return actual.buffer === text ? actual : null;
  }, 10000);
  assert.equal(input.input_type, 'textarea');
  assert.equal(input.buffer_len, bytes(text), 'native buffer reports UTF-8 byte length');
  return { node, input };
}
async function chooseMode(source: boolean, originalId: number) {
  phase = source ? 'select source mode' : 'return to rendered Markdown';
  if (await exists('notes.document.source')) {
    await click('notes.document.source');
  } else {
    await click('notes.document.toolbar.more');
    // The actual native popup selects its first command (查看源码) on
    // Return. Portaled menu text is not always exported in the generic tree.
    const popup = await h.waitFor(async () => {
      const focused = await h.focused();
      return focused.id && focused.id !== originalId && focused.test_id !== 'notes.document.toolbar.more'
        ? focused : null;
    }, 6000);
    assert.notEqual(popup.test_id, editorId);
    await press('return');
  }
  await h.waitFor(async () => (await exists('notes.format.bold')) !== source || null, 10000);
  const next = await visible(editorId);
  assert.equal(next.id, originalId, 'switch modes in the same native textarea');
  assert.equal((await h.focused()).id, originalId, 'mode switch returns focus to the editor');
}
async function enterBody() {
  if (!await exists(editorId)) {
    const target = await visible('notes.document.scroll');
    assert((await h.clickAt(target.rect.x + target.rect.w / 2, target.rect.y + Math.min(145, target.rect.h - 24))).ok);
  }
  const input = await visible(editorId);
  assert.equal((await h.focused()).id, input.id, 'visible native note body has focus');
}
async function openNotes() {
  await click('toolbar.new_session');
  await click('session.menu.notes');
  await visible('notes.workspace');
}
async function createObject(name: string, document = false) {
  if (document) {
    const row = await visible('notes.directory.row');
    assert((await h.mouseMove(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2)).ok);
    await click('notes.directory.add-document');
  } else await click('notes.directory.add');
  await click('notes.directory.name');
  await type(name);
  await click('notes.directory.confirm');
  await h.waitFor(async () => !await exists('notes.directory.name') || null, 10000);
}
async function freshNote() {
  await openNotes();
  await createObject(libraryName);
  await createObject(noteName, true);
  await h.waitFor(async () => (await h.query('notes.title')).some(node => isShown(node) && nodeText(node).includes(noteName)) || null, 10000);
  await enterBody();
  await editor('');
}
async function noteRecord() {
  const libraries = join(data, 'notes', 'libraries');
  const dirs = (await readdir(libraries, { withFileTypes: true })).filter(item => item.isDirectory());
  assert.equal(dirs.length, 1, 'fixture owns exactly one library');
  const documents = join(libraries, dirs[0].name, 'documents');
  const entries = (await readdir(documents)).filter(name => /^[0-9a-f]{32}\.json$/.test(name));
  assert.equal(entries.length, 1, 'fixture owns exactly one actual note');
  return join(documents, entries[0]);
}
async function savedBody(path: string, expected: string | readonly string[]) {
  return h.waitFor(async () => {
    // Do not swallow parse errors: a published partial record is a failure.
    const record = JSON.parse(await readFile(path, 'utf8'));
    return (typeof expected === 'string' ? record.body_md === expected : expected.includes(record.body_md)) ? record : null;
  }, 12000);
}
async function normalQuit() {
  const instance = processState;
  if (!instance) return;
  const result = await h.request('POST', '/zerowork/windows', { action: 'quit' });
  assert(result.ok, 'request normal native quit');
  const until = Date.now() + 15000;
  while (instance.child.exitCode == null && instance.child.signalCode == null && Date.now() < until) {
    try {
      for (const id of ['local.close.accept', 'session.close.accept']) {
        if (await exists(id)) await click(id);
      }
    } catch {
      // The owned RPC listener can close just before the process exits.
    }
    await Promise.race([instance.exit, h.sleep(100)]);
  }
  assert.equal(instance.child.exitCode, 0, 'normal native quit must return exit code 0');
  assert.equal(instance.child.signalCode, null);
  assert(!/keychain-access|keychain prompt/i.test(log), 'unexpected credential activity');
  await assertIsolatedUpdater();
  processState = undefined;
}
async function reopen(expected: string, launchLabel = 'reopen', readNativeBuffer = true) {
  phase = 'normal termination before fresh-note reopen';
  await normalQuit();
  await launch(launchLabel);
  await openNotes();
  if (!(await h.query('notes.title')).some(node => isShown(node) && nodeText(node).includes(noteName))) {
    if (!await exists('notes.document.select')) await press('b', { cmd: true, alt: true });
    const item = await h.waitFor(async () => (await h.query('notes.document.select')).find(
      node => isShown(node) && nodeText(node).includes(noteName)) ?? null, 10000);
    assert((await h.clickAt(item.rect.x + item.rect.w / 2, item.rect.y + item.rect.h / 2)).ok);
  }
  phase = 'reopen note in fresh native process';
  await enterBody();
  // The native input-state RPC serializes smaller buffers only. Long
  // documents are checked in storage and via live projected controls.
  if (readNativeBuffer) await editor(expected);
  assert.equal(JSON.parse(await readFile(await noteRecord(), 'utf8')).body_md, expected);
}
async function confirmGeometry() {
  const wide = (await visible('notes.workspace')).rect;
  assert((await h.resizeWindow(880, 630)).ok);
  const tight = await h.waitFor(async () => {
    const r = (await visible('notes.workspace')).rect;
    return r.w < wide.w - 200 ? r : null;
  }, 10000);
  const scroll = (await visible('notes.document.scroll')).rect;
  const editing = (await editor(richText)).node.rect;
  assert(scroll.w > 240 && scroll.h > 150 && editing.w > 180);
  assert(editing.x >= tight.x - 2 && editing.x + editing.w <= tight.x + tight.w + 2, 'common narrow editor stays inside note workspace');
  assert((await h.resizeWindow(1440, 900)).ok);
}

async function core() {
  phase = 'inject Chinese and Markdown as ordinary Unicode input';
  await type(richText);
  const first = await editor(richText);
  assert.equal(first.input.cursor_pos, bytes(richText));
  await confirmGeometry();

  phase = 'select an exact backward text range';
  await press('left', { shift: true });
  await press('left', { shift: true });
  await press('left', { shift: true });
  const before = await editor(richText);
  assert.equal(before.input.cursor_pos, bytes(richText) - 3);
  assert.equal(before.input.anchor, bytes(richText));
  await chooseMode(true, before.node.id);
  let current = (await editor(richText)).input;
  assert.equal(current.cursor_pos, before.input.cursor_pos);
  assert.equal(current.anchor, before.input.anchor, 'rendered → source retains directional selection');
  await chooseMode(false, before.node.id);
  current = (await editor(richText)).input;
  assert.equal(current.cursor_pos, before.input.cursor_pos);
  assert.equal(current.anchor, before.input.anchor, 'source → rendered retains directional selection');

  await chooseMode(true, before.node.id);
  await type('改');
  const changed = richText.slice(0, -3) + '改';
  await editor(changed);
  await chooseMode(false, before.node.id);
  await press('z', { cmd: true });
  current = (await editor(richText)).input;
  assert.equal(current.cursor_pos, before.input.cursor_pos);
  assert.equal(current.anchor, before.input.anchor, 'one canonical history restores the selected range');
  await press('z', { cmd: true, shift: true });
  await editor(changed);
  await press('z', { cmd: true });
  await editor(richText);
  console.log('PASS native Notes tab: Chinese UTF-8 input, wide/narrow workspace, same textarea/source focus, directional range, cross-mode undo/redo.');

  // The selected ASCII suffix collapses to its right edge; use document-end
  // navigation rather than using the fixture file to stage the edit.
  await press('right');
  assert.equal((await editor(richText)).input.cursor_pos, bytes(richText));
  await commitAndReopen();
}

async function save() {
  phase = 'inject Chinese for standalone IME and persistence case';
  await type(richText);
  assert.equal((await editor(richText)).input.cursor_pos, bytes(richText));
  await commitAndReopen();
}

async function commitAndReopen() {
  await press('s', { cmd: true });
  const path = await noteRecord();
  const beforeSave = await savedBody(path, richText);
  const prior = await open(path, 'r');
  let expected = richText;
  try {
    const previousInode = (await prior.stat()).ino;
    phase = 'framework synthetic preedit does not mutate draft or saved note';
    assert((await h.imePreedit('zhong', 5)).ok);
    await h.waitFor(async () => {
      const observed = (await editor(richText)).input;
      return observed.ime_phase === 'composing' && observed.ime_preedit_len === 5 ? observed : null;
    }, 10000);
    assert.equal(JSON.parse(await readFile(path, 'utf8')).body_md, richText);
    phase = 'framework synthetic commit exactly once';
    assert((await h.imeCommit('中')).ok);
    expected += '中';
    assert.equal((await editor(expected)).input.ime_preedit_len, 0);
    await press('s', { cmd: true });
    phase = 'complete old and new inode versions across atomic save';
    const after = await savedBody(path, expected);
    assert(after.revision > beforeSave.revision && after.id === beforeSave.id);
    assert.notEqual((await stat(path)).ino, previousInode, 'save replaces rather than truncating the existing record');
    assert.equal(JSON.parse(await prior.readFile('utf8')).body_md, richText, 'an existing file handle still sees the complete old record');
  } finally {
    await prior.close();
  }
  await reopen(expected);
  console.log('PASS native Notes tab: synthetic preedit/commit once, atomic replacement preserves complete old/new records, fresh process reads exact saved text. Real OS IME not tested.');
}

async function openFloatingFromLocal() {
  await click('toolbar.new_session');
  await click('session.menu.local');
  await visible('terminal.surface');
  phase = 'open Note float from a real Local tab';
  await press('n', { cmd: true, alt: true });
  await visible('notes.floating');
  await enterBody();
}

async function inspectExportMenu(trigger: string, body: string, record: string) {
  const before = await readFile(record);
  const top = (await readdir(root)).sort();
  const windows = (await h.windows()).windows;
  const owned = windows.filter(window => window.bound && !window.closing);
  assert.equal(owned.length, 1, 'capture only the fixture-owned native window');
  const active = await visible(editorId);
  assert.equal((await h.focused()).id, active.id);
  assert(!await exists('notes.export.status'), 'no export should be in progress');

  // This is only the in-app popover trigger; never select a format or open
  // AppKit's SavePanel. File RPC's generic tree elides portaled menu text.
  // Inspect the fixture window's own rendered pixels with local Vision OCR.
  await click(trigger);
  phase = 'observe both labels in the actual Note export menu: ' + trigger;
  await h.waitFor(async () => {
    const focus = await h.focused();
    return focus.component === 'PopoverContent' && focus.id !== active.id || null;
  }, 5000);
  const capture = join(root, 'fixture-export-menu.png');
  const recognition = [
    'ObjC.import("Foundation"); ObjC.import("Vision");',
    'function run(argv) {',
    '  const request = $.VNRecognizeTextRequest.alloc.init;',
    '  request.recognitionLevel = 1;',
    '  request.recognitionLanguages = $(["zh-Hans", "en-US"]);',
    '  request.usesLanguageCorrection = false;',
    '  const url = $.NSURL.fileURLWithPath($(argv[0]));',
    '  const image = $.VNImageRequestHandler.alloc.initWithURLOptions(url, $.NSDictionary.dictionary);',
    '  const error = Ref();',
    '  if (!image.performRequestsError($([request]), error)) throw Error("Vision OCR failed");',
    '  const lines = []; const results = request.results;',
    '  for (let i = 0; i < results.count; i++) {',
    '    const candidates = results.objectAtIndex(i).topCandidates(1);',
    '    if (candidates.count) lines.push(ObjC.unwrap(candidates.objectAtIndex(0).string));',
    '  }',
    '  return lines.join("\\n");',
    '}',
  ].join('\n');
  try {
    let observed = '';
    await h.waitFor(async () => {
      assert((await h.screenshot(capture, owned[0].window_id)).ok);
      observed = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', recognition, capture], {
        encoding: 'utf8', timeout: 7000, env: { ...process.env, ...fixtureHome },
      });
      return /\bHTML\b/.test(observed) && /\bPDF\b/.test(observed) || null;
    }, 8500).catch(err => { throw new Error(JSON.stringify({ observed }), { cause: err }); });
  } finally {
    await rm(capture, { force: true });
  }
  await press('escape');
  await h.waitFor(async () => (await h.focused()).id === active.id || null, 6000);
  await editor(body);
  assert.deepEqual(await readFile(record), before, 'menu reveal/dismiss must not rewrite the saved note');
  assert.deepEqual((await readdir(root)).sort(), top, 'no export file is produced');
  assert.deepEqual((await h.windows()).windows, windows, 'menu reveal/dismiss stays in the same native window');
  assert(!await exists('notes.export.status'), 'no export job was triggered');
}

async function float() {
  phase = 'create note content on native Notes tab';
  const body = '浮窗与页签共享的原始正文。';
  await type(body);
  await editor(body);
  const document = await noteRecord();
  await press('s', { cmd: true });
  await savedBody(document, body);
  await inspectExportMenu('notes.document.toolbar.more', body, document);
  await openFloatingFromLocal();
  await editor(body);
  await inspectExportMenu('notes.document.export', body, document);
  const mark = ' 浮窗改动';
  await press('right');
  assert((await h.key('down', { cmd: true })).ok);
  await type(mark);
  await editor(body + mark);
  await click('notes.floating.open-tab');
  await h.waitFor(async () => !await exists('notes.floating') || null, 10000);
  await enterBody();
  await editor(body + mark);
  await press('z', { cmd: true });
  await editor(body);
  await press('z', { cmd: true, shift: true });
  await editor(body + mark);
  await press('s', { cmd: true });
  await savedBody(document, body + mark);
  await reopen(body + mark);
  console.log('PASS native Note float/tab: Local shortcut, same document and shared undo/redo after transfer, exact record on restart.');
  console.log('PASS native Note menu: HTML/PDF visible in tab and floating popovers; dismiss keeps focus, note and window, without SavePanel.');
}

// Both routes target only our isolated Note. Background probes consume the key
// in AppKit's queue, before IMK: event delivery and composition are distinct tests.
async function localGateKey() {
  const n=inputObservations.length;
  await writeFile(join(root, 'owned-ime-key-45'),'1',{mode:0o600,flag:'wx'});
  await h.waitFor(async () => {
    await h.inputState(editorId);
    return inputObservations.slice(n).includes('down=0') || null;
  },2200);
  return inputObservations.slice(n);
}
async function inputGate() {
  phase='background input: process-local AppKit queue';
  const controlled=(await localGateKey()).split('\n').filter(s=>s.startsWith('ZW_NOTE_IME_QUEUED via=queue'));
  console.log('PROCESS-LOCAL AppKit route, background queue interceptions='+controlled.length,controlled.join('\n'));
  assert.equal(controlled.length,2);
  assert(controlled.some(x=>x.includes('down=1'))&&controlled.some(x=>x.includes('down=0')));
  assert(controlled.every(x=>x.includes('text=1 isolated=0')&&x.includes('foreground=0')));
  assert.equal((await h.inputState(editorId)).buffer,'');
  console.log('PASS: known process-local down/up reach a real native Note and stop BEFORE the input method.');
}
type Candidate = { id:number; owner:string; x:number; y:number; w:number; h:number };
type Desktop = { front:number; frontWindow:number; source:string; uptime:number; candidates:Candidate[]; ownedDockName?:string; ownedActivationPolicy?:number; ownedHidden?:boolean; ownedOnScreen?:number[]; runLoopTicks?:number };
const observeDesktop = (timeout=9000): Omit<Desktop,'candidates'> => JSON.parse(execFileSync(systemDriver,['focused'],{encoding:'utf8',timeout}));
const traceTime=(line: string|undefined)=>Number(line?.match(/uptime=(\d+\.\d+)/)?.[1]??NaN);
const latestIME = (marker: string) => inputObservations.split('\n').filter(s=>s.startsWith('ZW_NOTE_IME_'+marker)).at(-1);
const hiddenReady = 'ready=0 prepared=1 visible=0 external=0 active=0 key=0 pinyin=0';
function watchOwnDesktop(pid:number) {
  let desk:Desktop|undefined, tail='', failed:Error|undefined, closing=false;
  const samples:Desktop[]=[];
  const child=spawn(systemDriver,['watch',String(pid),testExecutable],{stdio:['ignore','pipe','pipe']});
  const stopped=new Promise<void>(finish=>child.once('close',(code,signal)=>{
    if (!closing) failed=new Error(`desktop observer stopped: code=${code} signal=${signal}`);
    finish();
  }));
  child.on('error',err=>{ failed=err; });
  child.stdout?.on('data', chunk => {
    const lines=(tail+String(chunk)).split('\n'); tail=lines.pop()??'';
    for (const line of lines) {
      try { desk=JSON.parse(line) as Desktop; } catch { failed=new Error('invalid desktop observer response'); continue; }
      samples.push(desk);
      // The observer samples at most every 100 ms. Keep the pre-key baseline
      // for the entire 65-second native input window.
      if (samples.length > 750) samples.shift();
    }
  });
  return {
    state: () => { if(failed) throw failed; return desk; },
    samples,
    close: async () => {
      closing=true;
      child.kill('SIGTERM');
      await Promise.race([stopped,h.sleep(750)]);
    },
  };
}
async function waitParked() {
  assert.equal((await h.focused()).id,(await visible(editorId)).id);
  await h.waitFor(async () => {
    await h.inputState(editorId);
    return latestIME('READINESS')?.includes(hiddenReady) || null;
  },4000);
  assert.equal((await h.inputState(editorId)).buffer,'');
  assert.equal(JSON.parse(await readFile(await noteRecord(),'utf8')).body_md,'');
}
// Input readiness is owned by the same AppKit process as the actual
// NSTextInputContext, not a delayed external desktop snapshot.
function fixtureInputReady(line: string|undefined, exactWindow:number):boolean {
  return exactWindow>0 &&
    line===`ZW_NOTE_IME_READINESS ready=1 prepared=1 visible=1 external=1 active=1 key=1 pinyin=1 window=${exactWindow}`;
}
function verifyOwnFocusDecision() {
  const good='ZW_NOTE_IME_READINESS ready=1 prepared=1 visible=1 external=1 active=1 key=1 pinyin=1 window=3';
  assert(fixtureInputReady(good,3), 'native focus progress is independent of a stale sidecar');
  assert(!fixtureInputReady(good,4),'another window cannot consume the typing sample');
  assert(!fixtureInputReady(good.replace('active=1','active=0'),3));
  assert(!fixtureInputReady(good.replace('key=1','key=0'),3));
  assert(!fixtureInputReady(good.replace('pinyin=1','pinyin=0'),3));
}
async function pinyinStage() {
  verifyOwnFocusDecision();
  phase='park real Note with key-window capability, but no system focus';
  await waitParked();
  assert(latestIME('FOCUS_LATCH_CHECKED'),'focus deadline starts exactly once, on the first eligible focus');
  phase='prove hidden fixture refuses display without a fresh manual-click opt-in';
  await writeFile(join(root,'owned-note-show'),'1',{mode:0o600,flag:'wx'});
  await h.waitFor(async () => {
    await h.inputState(editorId);
    return latestIME('EXPOSURE_REFUSED') || null;
  },2600);
  assert(latestIME('READINESS')?.includes(hiddenReady));
  assert(!latestIME('WINDOW_ORDERED'));
  const pid=processState!.child.pid!;
  const observer=watchOwnDesktop(pid);
  try {
    const state=await h.waitFor(async()=>{
      const s=observer.state();
      return (s?.runLoopTicks??0)>=2 ? s : null;
    },7000);
    assert.notEqual(state.front,pid);
    assert.equal(state.candidates.length,0,'no observation of other apps’ candidate windows');
    console.log('Apple Pinyin initially selected: '+(state.source==='com.apple.inputmethod.SCIM.ITABC'));
  } finally { await observer.close(); }
  console.log('PASS: exact-window focus fixture decision, AppKit observer RunLoop heartbeat, and refusal to show.');
  console.log('PASS: prepared editor is capable of becoming key, but app/window never gains focus or visibility; unauthorized display signal was refused. No system IME exercised.');
}

async function waitForRelease() {
  const rl=createInterface({input:process.stdin,terminal:false});
  const timer=setTimeout(()=>rl.close(),180_000);
  try {
    for await (const line of rl) {
      assert.equal(line,'show-isolated-note','operator must explicitly release the parked fixture');
      return;
    }
    throw new Error('parked Note was not released; no window was shown');
  } finally { clearTimeout(timer); rl.close(); process.stdin.pause(); }
}
async function waitForLiveNote<T>(predicate:()=>Promise<T|null|undefined>, limit:number, poll=50):Promise<T> {
  const {child}=processState!;
  const ensureRunning=()=>{
    assert(child.exitCode===null && child.signalCode===null,
      `isolated Note PID ${child.pid} exited: code=${child.exitCode} signal=${child.signalCode}`);
  };
  const until=performance.now()+limit;
  while(performance.now()<until) {
    ensureRunning();
    const value=await predicate();
    ensureRunning();
    if(value!==null && value!==undefined && value!==false) return value;
    await h.sleep(poll);
  }
  ensureRunning();
  throw new Error('live Note predicate timed out after '+limit+'ms');
}
async function pinyin() {
  const pid=processState!.child.pid!;
  phase='park real Note before presenting an explicitly approved test window';
  await waitParked();
  const file=await noteRecord();
  const observer=watchOwnDesktop(pid);
  const {samples}=observer;
  const same=(a:Candidate,b:Candidate)=>a.id===b.id&&a.x===b.x&&a.y===b.y&&a.w===b.w&&a.h===b.h;
  try {
    const baseline=await waitForLiveNote(async()=>observer.state()??null,6500);
    assert.notEqual(baseline.front,pid);
    assert.equal(baseline.source,'com.apple.inputmethod.SCIM.ITABC','Apple Pinyin must already be selected');
    assert.equal(baseline.ownedActivationPolicy,1);
    phase='parked unshown, awaiting separate operator release';
    console.log('PARKED: private Note ready; no window, no Dock entry, unchanged keyboard focus. Awaiting explicit release.');
    await waitForRelease();
    const previous=observer.state();
    assert(previous && previous.front>0 && previous.front!==pid && previous.frontWindow>0,
      'must verify the exact incumbent desktop window before showing the test');
    formerFront={front:previous.front,frontWindow:previous.frontWindow};
    await writeFile(join(root,'owned-note-show'),'1',{mode:0o600,flag:'wx'});
    phase='verify explicit test window onscreen and keyboard focus unchanged before handoff';
    await waitForLiveNote(async()=>latestIME('WINDOW_ORDERED')?.includes('visible=1 regular=1 foreground=0') || null,4800);
    const evidence=await waitForLiveNote(async()=>{
      const ready=latestIME('SCREEN_READY');
      const win=Number(ready?.match(/ id=(\d+) /)?.[1]??0);
      const s=observer.state();
      return win>0 && s?.ownedActivationPolicy===0 && s.ownedOnScreen?.includes(win) &&
        s.front===previous.front && s.frontWindow===previous.frontWindow && s.uptime>=traceTime(ready)
        ? {win, ready, old:s.frontWindow} : null;
    },5000);
    console.log('READY-VISIBLE: “ZeroWork Note 拼音测试” is onscreen with non-occluded pixels. Exact owned window '+evidence.win+
      '; prior frontmost window unchanged. Click the small window’s Notes body within 3 minutes.');
    phase='wait for a real user click in the visible test window, without requesting activation';
    await waitForLiveNote(async()=>fixtureInputReady(latestIME('READINESS'),evidence.win) ||
      null,180000,50);
    const entry=traceTime(latestIME('INPUT_READY'));
    assert(entry>0, 'owned native entry timer must exist before asking for input');
    console.log('FOCUSED-RECORDING: real key window/Apple Pinyin confirmed; 60 seconds. Type n (pause briefly), ihao, choose 你好, then n, Esc, Cmd+S.');
    const inputDeadline=performance.now()+60000;
    const inputTime=()=>Math.max(500,inputDeadline-performance.now());
    phase='first physical n reaches Apple IME and composes without changing persisted Markdown';
    await waitForLiveNote(async()=>{
      if (!latestIME('FIRST_N') || !latestIME('HANDLE before') ||
          !inputObservations.split('\n').some(s=>s.startsWith('ZW_NOTE_IME_MARKED')&&s.includes('length=1 exactN=1'))) return null;
      const s=await h.inputState(editorId);
      return s.ime_phase==='composing'&&s.ime_preedit_len>=1&&s.buffer===''&&
          JSON.parse(await readFile(file,'utf8')).body_md==='' || null;
    },inputTime(),35);
    // Time-order against the exact popup lifetime, without requesting screen images.
    phase='observe Apple-owned new candidate window, then actual 你好 from user selection';
    await waitForLiveNote(async()=> {
      const s=await h.inputState(editorId);
      return latestIME('COMMITTED_SAMPLE') && s.buffer==='你好' && s.ime_preedit_len===0 || null;
    },inputTime(),45);
    const first=traceTime(latestIME('FIRST_N')), commit=traceTime(latestIME('COMMITTED_SAMPLE'));
    assert(first>0 && commit>first);
    phase='a second marked-text sequence is canceled, then exact Markdown is saved';
    await waitForLiveNote(async()=>{
      const cancel=traceTime(latestIME('CANCEL_KEY'));
      const second=inputObservations.split('\n').filter(s=>s.startsWith('ZW_NOTE_IME_MARKED')).some(
        s=>traceTime(s)>commit&&traceTime(s)<cancel&&s.includes('length=1 exactN=1'));
      const s=await h.inputState(editorId);
      return second && s.buffer==='你好' && s.ime_preedit_len===0 &&
          JSON.parse(await readFile(file,'utf8')).body_md==='你好' || null;
    },inputTime(),40);
    console.log('PASS actual physical n → Apple marked text → 你好; second composition canceled; exact persisted UTF-8.');
    phase='independent Apple candidate-window verification';
    // A failure to observe this sidecar evidence must not erase the exact
    // native input, cancel and persisted-byte evidence printed above.
    observer.state();
    const beforeKey=samples.filter(s=>s.front===pid&&s.uptime<first).at(-1);
    assert(beforeKey, 'pause after clicking the Note body so the test can observe a before-input baseline');
    const candidate=samples.flatMap(s=>s.front===pid&&s.uptime>=first&&s.uptime<commit?s.candidates:[]).find(c=>
        (c.owner==='com.apple.inputmethod.SCIM'||c.owner==='com.apple.SCIM-Container')&&!beforeKey.candidates.some(old=>same(c,old)));
    assert(candidate, 'exact commit reached the editor but the Apple candidate popup was not independently witnessed');
    await waitForLiveNote(async()=>samples.some(s=>s.front===pid&&s.uptime>=commit&&!s.candidates.some(c=>same(c,candidate))) || null,inputTime(),45);
    console.log('PASS Apple candidate window independently appeared before commit and disappeared afterward.');
    console.log('Observed source and first-key order (only actual delivered events):\n'+inputObservations.trim());
  } finally { await observer.close(); }
}

async function panel() {
  const body = '# 原生导出\n\n现场面板导出正文。';
  await type(body);
  await editor(body);
  const path = await noteRecord();
  await press('s', { cmd: true });
  await savedBody(path, body);
  const record = await readFile(path);
  let serial = 0, highlighted = 0;
  for (const format of ['html', 'pdf', 'md'] as const) {
    const target = join(root, noteName + '.' + format);
    for (const action of ['cancel', 'save'] as const) {
      phase = 'select ' + format + ' from the real Note menu; AppKit ' + action;
      await click('notes.document.toolbar.more');
      await h.waitFor(async () => (await h.focused()).component === 'PopoverContent' || null, 5000);
      // The menu retains its highlighted row on reopening with the same items.
      const index = format === 'html' ? 2 : format === 'pdf' ? 3 : 4;
      while (highlighted < index) { await press('down'); ++highlighted; }
      await press('return');
      const marker = 'ZW_NOTE_PANEL_ACTION ' + (++serial) + ' ' + action + ' ' + format;
      await h.waitFor(async () => log.includes(marker) || null, 14000);
      if (action === 'save') {
        let diagnostic = '';
        await h.waitFor(async () => {
          try { execFileSync(systemDriver, ['confirm-panel', String(processState!.child.pid), testExecutable, format === 'md' ? '保存' : '导出'], { timeout: 1600, stdio: ['ignore','pipe','pipe'] }); return true; }
          catch (err: any) { diagnostic = String(err.stderr ?? err); return null; }
        }, 5500).catch(err => { throw new Error(diagnostic, { cause: err }); });
      }
      await h.waitFor(async () => log.includes('ZW_NOTE_PANEL_DISMISSED ' + serial) || null, 9000);
      if (action === 'cancel') {
        await assert.rejects(stat(target), { code: 'ENOENT' });
      } else {
        const bytes = await h.waitFor(async () => readFile(target).catch(() => null), 12000);
        if (format === 'html') assert(bytes.toString('utf8').includes('现场面板导出正文。'));
        else if (format === 'md') assert(bytes.equals(Buffer.from(body)), 'Markdown preserves the exact UTF-8 bytes');
        else assert(bytes.subarray(0, 5).equals(Buffer.from('%PDF-')) && bytes.includes(Buffer.from('%%EOF')));
        const expected = format === 'md' ? 'Markdown 已另存' : format.toUpperCase() + ' 已导出';
        await h.waitFor(async () => (await h.query('notifications.title')).some(
          node => isShown(node) && nodeText(node).includes(expected)) || null, 7000);
        assert(!await exists('notes.export.status'), 'export receipt should use global notification');
      }
      assert.deepEqual(await readFile(path), record, 'an export must not rewrite the Note');
      assert(!log.includes('ZW_NOTE_PANEL_FAIL'));
    }
  }
  console.log('PASS actual Note > More > HTML/PDF/Markdown: six native NSSavePanel cancel/confirm routes, actual files and success receipts, byte-exact Markdown; private background fixture; no dialog was driven on the installed app.');
}

async function table() {
  phase = 'render table in active native editor';
  await type(tableText);
  await editor(tableText);
  const document = await noteRecord();
  await press('s', { cmd: true });
  await savedBody(document, tableText);
  const cell = (text: string) => h.waitFor(async () =>
    (await h.query('textarea.cell')).find(node => isShown(node) && nodeText(node).trim() === text) ?? null, 10000);
  const second = await cell('第二列');
  await cell('左二');
  phase = 'click the second CJK cell inside its native rectangle';
  assert((await h.clickAt(second.rect.x + Math.min(second.rect.w / 2, 25), second.rect.y + second.rect.h / 2)).ok);
  const position = (await editor(tableText)).input.cursor_pos;
  const [secondStart, secondEnd] = byteRange(tableText, '第二列');
  assert(position >= secondStart && position <= secondEnd, 'click maps to UTF-8 offset inside the second cell');
  phase = 'actual Tab and Shift+Tab navigate without altering raw table markers';
  await press('tab');
  const [thirdStart, thirdEnd] = byteRange(tableText, '左二');
  let input = (await editor(tableText)).input;
  assert.equal(input.anchor, thirdStart, 'Tab starts the selection at the next cell');
  assert.equal(input.cursor_pos, thirdEnd, 'Tab selects the entire next cell');
  await press('tab', { shift: true });
  input = (await editor(tableText)).input;
  assert.equal(input.anchor, secondStart, 'Shift+Tab starts the selection at the previous cell');
  assert.equal(input.cursor_pos, secondEnd, 'Shift+Tab selects the entire previous cell');
  const id = (await visible(editorId)).id;
  await chooseMode(true, id);
  await editor(tableText);
  assert(!await exists('textarea.cell'), 'source mode shows raw table, not structured cells');
  await chooseMode(false, id);
  await cell('第二列');
  await press('s', { cmd: true });
  await savedBody(document, tableText);
  await reopen(tableText);
  console.log('PASS native table: second CJK cell caret, Tab/Shift+Tab, source and saved pipe markup retained.');
}

async function tablePending() {
  const header = '| 甲 | 乙 |\r\n| --- | --- |\r\n';
  const row = '| 中文 | 右侧 |\r\n';
  const newRow = '|  |  |\r\n';
  const tail = '\r\n' + Array.from({ length: 180 }, () => '长文原文不应被改变。'.repeat(10)).join('\r\n\r\n') + '\r\n最后一段\r\n';
  const body = header + row + tail;
  assert(bytes(body) > 40 * 1024, 'the native document uses the asynchronous syntax cache');
  phase = 'reopen a long CRLF table document from isolated storage';
  const initial = '待替换的隔离测试正文';
  await type(initial);
  await editor(initial);
  await press('s', { cmd: true });
  const path = await noteRecord();
  const record = await savedBody(path, initial);
  await normalQuit();
  await writeFile(path, JSON.stringify({ ...record, body_md: body }), { mode: 0o600 });
  await reopen(body, 'long-table', false);

  await press('up', { cmd: true });
  const left = await h.waitFor(async () => (await nativeCell('中文')) ?? null, 10000);
  assert((await h.clickAt(left.rect.x + Math.min(left.rect.w / 2, 12), left.rect.y + left.rect.h / 2)).ok);
  const active = await visible(editorId);
  assert.equal((await h.focused()).id, active.id);

  const typed = '新';
  const insertions = (target: string, insertion: string) =>
    Array.from({ length: target.length + 1 }, (_, i) => target.slice(0, i) + insertion + target.slice(i));
  const firstVersions = insertions('中文', typed);
  phase = 'send Return directly after editing a displayed cell in a long document';
  // Do not wait for a fresh query or a newly rendered table between these keys.
  // The Cx unit case additionally asserts the exact revision is still pending.
  await type(typed);
  await press('return');
  await press('s', { cmd: true });
  const withNewRow = await savedBody(path, firstVersions.map(value => header + row.replace('中文', value) + newRow + tail));
  const firstValue = firstVersions.find(value => withNewRow.body_md === header + row.replace('中文', value) + newRow + tail)!;
  const firstEditedRow = row.replace('中文', firstValue);
  await press('z', { cmd: true });
  await press('s', { cmd: true });
  await savedBody(path, header + firstEditedRow + tail);

  phase = 'send Tab directly after a second edit; verify focus and exact cell range';
  const next = '续';
  await type(next);
  await press('tab');
  assert.equal((await h.focused()).id, active.id, 'Tab keeps focus inside the original editor');
  // Typing next must replace the entire right cell, not append text or
  // navigate out of the editor. The isolated stored body is the byte oracle.
  const marker = '核验右格';
  await type(marker);
  await press('s', { cmd: true });
  const secondVersions = insertions(firstValue, next);
  const replaced = (value: string) => header + row.replace('中文', value).replace('右侧', marker) + tail;
  const saved = await savedBody(path, secondVersions.map(replaced));
  const secondValue = secondVersions.find(value => saved.body_md === replaced(value))!;
  const final = header + row.replace('中文', secondValue) + tail;
  await press('z', { cmd: true });
  await press('s', { cmd: true });
  await savedBody(path, final);
  await reopen(final, 'long-table-verify', false);
  await press('up', { cmd: true });
  await h.waitFor(async () => (await nativeCell(secondValue)) ?? null, 10000);
  await h.waitFor(async () => (await nativeCell('右侧')) ?? null, 10000);
  console.log('PASS native long table: edit then Return/Tab, correct cell selection, exact CRLF and distant text after restart.');
}

const tableRows = (tag: string, right = `${tag}最右`) => {
  const middle = Array.from({ length: 14 }, (_, n) => String(n + 1));
  const row = (values: string[]) => `| ${values.join(' | ')} |`;
  return [row([`${tag}首标题`, ...middle.map(n => '列' + n), `${tag}末标题`]),
    row(Array(16).fill('---')), row([`${tag}首格`, ...middle, right])].join('\n');
};
const nativeCell = async (content: string) => (await h.query('textarea.cell'))
  .find(node => isShown(node) && nodeText(node).trim() === content);

async function wide() {
  const text = `上方正文\n\n${tableRows('表甲')}\n\n中间正文\n\n${tableRows('表乙')}\n\n下方正文`;
  phase = 'inject two wide tables into the visible native editor';
  await type(text);
  const full = await editor(text);
  phase = 'render the same two tables in a narrow native editor';
  assert((await h.resizeWindow(880, 800)).ok);
  await h.waitFor(async () => (await visible(editorId)).rect.w < full.node.rect.w - 200 || null, 10000);
  // In compact Notes a visible library is a modal overlay, not an inert sidebar.
  if (await exists('notes.navigation.dismiss')) {
    // Compact Notes uses its own dismiss entry; the docked title-bar control
    // is what collapses the whole-column rail.
    await click(await exists('notes.navigation.toggle') ? 'notes.navigation.toggle' : 'sidebar.collapse');
    await h.waitFor(async () => !await exists('notes.navigation.dismiss') || null, 10000);
  }
  const narrowed = await visible(editorId);
  if ((await h.focused()).id !== narrowed.id) {
    assert((await h.clickAt(narrowed.rect.x + 18, narrowed.rect.y + 12)).ok);
  }
  assert.equal((await h.focused()).id, narrowed.id, 'narrow editor must own keyboard and pointer focus');
  await press('up', { cmd: true });
  const first = await editor(text);
  const shownCell = (content: string) => h.waitFor(async () => {
    const hit = await nativeCell(content);
    if (!hit) return null;
    const { x, w, y, h: height } = first.node.rect;
    return hit.rect.x > x - 2 && hit.rect.x + 14 < x + w &&
      hit.rect.y >= y - 2 && hit.rect.y < y + height ? hit : null;
  }, 10000);
  phase = 'locate the first table inside the narrow viewport';
  const left = await shownCell('表甲首格');
  phase = 'locate the second table without panning';
  const separate = await shownCell('表乙首格');
  const rightInitially = await nativeCell('表甲最右');
  assert(!rightInitially || rightInitially.rect.x >= first.node.rect.x + first.node.rect.w - 2, 'rightmost cell starts outside the scroll viewport');

  phase = 'horizontal wheel shifts the first table only, not the document';
  assert((await h.scrollAt(left.rect.x + 15, left.rect.y + left.rect.h / 2, -2000, 0)).ok);
  const last = await shownCell('表甲最右');
  await shownCell('表甲末标题');
  const other = await shownCell('表乙首格');
  assert(Math.abs(other.rect.x - separate.rect.x) < 2, 'pan leaves the second table fixed');
  assert(Math.abs(other.rect.y - separate.rect.y) < 2, 'horizontal pan does not vertically scroll the document');
  const afterPan = await editor(text);
  assert.equal(afterPan.input.scroll_x, first.input.scroll_x, 'the whole editor is not horizontally scrolled');
  assert.equal(afterPan.node.id, first.node.id);

  phase = 'click the revealed rightmost cell in the original native editor';
  assert((await h.clickAt(last.rect.x + 15, last.rect.y + last.rect.h / 2)).ok);
  assert.equal((await h.focused()).id, first.node.id, 'revealed cell focuses the original editor');
  const clicked = (await editor(text)).input.cursor_pos;
  const [start, end] = byteRange(text, '表甲最右');
  assert(clicked >= start && clicked <= end, 'rightmost cell hit resolves to its original UTF-8 range');
  await press('tab', { shift: true });
  const previous = (await editor(text)).input;
  const adjacent = text.indexOf('14 | 表甲最右');
  assert(adjacent >= 0);
  assert.equal(previous.anchor, bytes(text.slice(0, adjacent)));
  assert.equal(previous.cursor_pos, previous.anchor + 2);
  console.log('PASS native narrow wide-table: local horizontal wheel moves all first-table rows, leaves second table fixed, revealed cell hit and keyboard retain raw Markdown.');
}

async function compose() {
  const tail = '中🪶';
  const body = '浮窗正文\n\n' + tableRows('表甲', tail) + '\n';
  await type(body);
  await editor(body);
  await openFloatingFromLocal();
  await editor(body);
  phase = 'resize the native floating Note and reveal its rightmost wide-table cell';
  const beforeResize = (await visible('notes.floating')).rect;
  assert((await h.resizeWindow(880, 700)).ok);
  const floating = await h.waitFor(async () => {
    const node = (await h.query('notes.floating')).find(isShown);
    return node && node.rect.w < beforeResize.w - 120 && node.rect.x + node.rect.w <= 884 ? node.rect : null;
  }, 10000);
  const left = await h.waitFor(async () => await nativeCell('表甲首格') ?? null, 10000);
  assert((await h.scrollAt(left.rect.x + 14, left.rect.y + left.rect.h / 2, -2000, 0)).ok);
  const previous = await h.waitFor(async () => await nativeCell('14') ?? null, 10000);
  await h.waitFor(async () => await nativeCell(tail) ?? null, 10000);
  assert((await h.clickAt(previous.rect.x + 8, previous.rect.y + previous.rect.h / 2)).ok);
  await press('tab');
  const [start, end] = byteRange(body, tail);
  const selected = (await editor(body)).input;
  assert.equal(selected.anchor, start);
  assert.equal(selected.cursor_pos, end);
  await press('right');
  phase = 'CJK and emoji boundary with an on-row native caret in the floating Note';
  const afterEmoji = await editor(body);
  assert.equal(afterEmoji.input.cursor_pos, end, 'caret is after the complete emoji');
  assert.equal(afterEmoji.input.anchor, -1);
  const cell = await h.waitFor(async () => await nativeCell(tail) ?? null, 10000);
  function caretOnRow(input: typeof afterEmoji.input) {
    const caret = input.cursor_rect;
    assert(caret && caret.h > 0 && Number.isFinite(caret.x + caret.y), 'must observe a native caret');
    assert(caret.x >= floating.x && caret.x <= floating.x + floating.w + 2, 'caret stays inside the floating Note');
    assert(caret.y < cell.rect.y + cell.rect.h + 2 && caret.y + caret.h >= cell.rect.y - 2, 'caret vertically overlaps the active table row');
  }
  caretOnRow(afterEmoji.input);
  phase = 'synthetic composition stays on that row without changing the draft';
  assert((await h.imePreedit('ni', 2)).ok);
  const composing = await h.waitFor(async () => {
    const observed = (await editor(body)).input;
    return observed.ime_phase === 'composing' && observed.ime_preedit_len === 2 ? observed : null;
  }, 10000);
  // Inspect the actual cell tree while the marked text is still active.
  // A source fallback would replace this entire row with pipe-delimited text.
  const markedCell = await h.waitFor(async () => await nativeCell(tail + 'ni') ?? null, 10000);
  assert.equal(markedCell.rect.y, cell.rect.y);
  assert.equal(markedCell.rect.w, cell.rect.w);
  caretOnRow(composing);
  assert((await h.imeCommit('你')).ok);
  const original = Buffer.from(body, 'utf8');
  const expected = original.subarray(0, end).toString() + '你' + original.subarray(end).toString();
  await editor(expected);
  await press('z', { cmd: true });
  await editor(body);
  await press('z', { cmd: true, shift: true });
  await editor(expected);
  phase = 'save the composition while still in the narrow floating Note';
  await visible('notes.floating');
  await press('s', { cmd: true });
  await savedBody(await noteRecord(), expected);
  await reopen(expected);
  console.log('PASS native narrow floating caret: rightmost wide-table cell after CJK/emoji, synthetic composition, undo/redo and reopened text. Logical editor geometry, not OS candidate panel.');
}

async function formula() {
  const supported = String.raw`\frac{j^2}{\sqrt{x}}`;
  const raw = String.raw`\text{😀}`;
  const body = '前文\n\n$$\n' + supported + '\n$$\n\n行内 $q^2$ 保持源码。\n\n$$\n' + raw + '\n$$\n\n最后。';
  await type(body);
  const initial = await editor(body);
  phase = 'native application paints a display equation, not its markup';
  const block = await visible('textarea.native-block');
  assert(block.rect.w > 20 && block.rect.h > 20, 'native formula reserves the measured height');
  assert.equal((await h.query('textarea.native-block')).filter(isShown).length, 1, 'no outline fallback must not fabricate another equation');
  const [offset] = byteRange(body, supported);
  phase = 'exact native mouse press on formula enters source on the same canvas';
  assert((await h.clickAt(block.rect.x + block.rect.w / 2, block.rect.y + block.rect.h / 2)).ok);
  await h.waitFor(async () => !await exists('textarea.native-block') || null, 10000);
  const unfolded = await editor(body);
  assert.equal(unfolded.node.id, initial.node.id);
  assert.equal(unfolded.input.cursor_pos, offset);
  // Native mouse-down anchors drag at the same byte; equal anchor/head is
  // the real collapsed selection. Keyboard navigation clears its anchor.
  assert.equal(unfolded.input.anchor, offset);

  phase = 'synthetic IME composition keeps math source visible without mutating the draft';
  assert((await h.imePreedit('ni', 2)).ok);
  await h.waitFor(async () => {
    const input = (await editor(body)).input;
    return input.ime_phase === 'composing' && input.ime_preedit_len === 2 ? input : null;
  }, 10000);
  assert(!await exists('textarea.native-block'));
  assert((await h.imeCommit('y+')).ok);
  const source = Buffer.from(body, 'utf8');
  const edited = source.subarray(0, offset).toString() + 'y+' + source.subarray(offset).toString();
  await editor(edited);
  await press('z', { cmd: true });
  await editor(body);

  phase = 'leave the display block, round-trip source mode and reopen exact Markdown';
  // From the first source line of the formula, three Up moves leave its range.
  await press('up');
  await press('up');
  await press('up');
  await visible('textarea.native-block');
  await chooseMode(true, initial.node.id);
  await h.waitFor(async () => !await exists('textarea.native-block') || null, 10000);
  await editor(body);
  await chooseMode(false, initial.node.id);
  await visible('textarea.native-block');
  await press('s', { cmd: true });
  await savedBody(await noteRecord(), body);
  await reopen(body);
  await visible('textarea.native-block');
  console.log('PASS native display math: measured render geometry, exact click-to-edit UTF-8 position, synthetic IME and undo, non-vector fallback, source switch and preserved Markdown after restart. Synthetic composition; real OS IME not tested.');
}

async function inline() {
  const expression = String.raw`\frac{j^2}{\sqrt{x}}`;
  const math = '$' + expression + '$';
  const words = 'Before alpha beta gamma delta epsilon theta omega alpha beta gamma delta epsilon ';
  const unsupported = 'right שלום $q^2$ tail';
  const body = words + math + ' after formula next words.\n\n' + unsupported + '\n\nEND';
  await type(body);
  const open = await editor(body);
  phase = 'paint a native inline formula and its actual shaped neighbours';
  const wide = await visible('textarea.inline-formula');
  assert(wide.rect.w > 12 && wide.rect.h > 12);
  assert((await h.query('textarea.inline-text')).filter(isShown).length > 4);
  assert.equal((await h.query('textarea.inline-formula')).filter(isShown).length, 1, 'mixed RTL line remains literal');

  phase = 'narrow the window and retain the wrapped formula geometry';
  assert((await h.resizeWindow(810, 710)).ok);
  await h.waitFor(async () => (await h.query(editorId)).some(node =>
    isShown(node) && node.rect.w < open.node.rect.w - 70
  ) || null, 12000);
  // On the compact breakpoint the previously pinned directory becomes an
  // intentional input-blocking overlay. Dismiss it explicitly before
  // reading hit coordinates from the newly visible native canvas.
  if (await exists('notes.navigation.dismiss')) {
    await click('notes.navigation.dismiss');
    await h.waitFor(async () => !await exists('notes.navigation.dismiss') || null, 10000);
  }
  const block = await visible('textarea.inline-formula');
  assert(block.rect.w > 12 && block.rect.h > 12);
  assert((await h.query('textarea.inline-text')).filter(isShown).length > 4);
  const [editAt] = byteRange(body, expression);
  phase = 'click the painted inline native formula';
  const clicked = await h.clickAt(block.rect.x + block.rect.w / 2, block.rect.y + block.rect.h / 2);
  assert(clicked.ok);
  const unfolded = await editor(body);
  assert.equal(unfolded.node.id, open.node.id);
  assert.equal(unfolded.input.cursor_pos, editAt, JSON.stringify({ formula: block.rect, editor: unfolded.node.rect, focused: await h.focused(), clicked, measuredCursor: unfolded.input.cursor_rect }));
  assert.equal(unfolded.input.anchor, editAt);
  await h.waitFor(async () => !await exists('textarea.inline-formula') || null, 10000);
  phase = 'IME commit followed by one undo retains the exact canonical formula';
  assert((await h.imePreedit('ni', 2)).ok);
  await h.waitFor(async () => {
    const input = (await editor(body)).input;
    return input.ime_phase === 'composing' && input.ime_preedit_len === 2 ? input : null;
  }, 10000);
  assert(!await exists('textarea.inline-formula'));
  assert((await h.imeCommit('y+')).ok);
  const original = Buffer.from(body, 'utf8');
  await editor(original.subarray(0, editAt).toString() + 'y+' + original.subarray(editAt).toString());
  await press('z', { cmd: true });
  await editor(body);
  for (let i = 0; i < 6; ++i) await press('down');
  await visible('textarea.inline-formula');

  phase = 'toggle the same native editor to source and verify reopening';
  // At this width the toolbar enters its real More-menu path.
  await chooseMode(true, open.node.id);
  await h.waitFor(async () => !await exists('textarea.inline-formula') || null, 10000);
  await editor(body);
  await chooseMode(false, open.node.id);
  await visible('textarea.inline-formula');
  await press('s', { cmd: true });
  await savedBody(await noteRecord(), body);
  await reopen(body);
  await visible('textarea.inline-formula');
  console.log('PASS native inline formula: current window font, narrow vector geometry, exact mouse edit position, synthetic composition, undo, literal bidi fallback, source round-trip and restart.');
}

async function inlineCrlf() {
  const expression = String.raw`\frac{j^2}{\sqrt{x}}`;
  const first = 'Before $' + expression + '$ after';
  const lf = first + '\n\nright שלום $q^2$ tail\n\n**styled** $w^2$ text\n\nEND';
  const crlf = lf.replaceAll('\n', '\r\n');
  phase = 'save and then replace only the isolated fixture note with actual CRLF';
  await type(lf);
  await editor(lf);
  await press('s', { cmd: true });
  const file = await noteRecord();
  const saved = await savedBody(file, lf);
  await normalQuit();
  // The native text input path may normalize pasted line endings. Seed the
  // real stored Markdown of this test's private note after its app exits.
  await writeFile(file, JSON.stringify({ ...saved, body_md: crlf }), { mode: 0o600 });
  await reopen(crlf, 'crlf-open');

  phase = 'paint the saved CRLF inline formula while preserving literal styled and bidi fallbacks';
  const block = await visible('textarea.inline-formula');
  assert.equal((await h.query('textarea.inline-formula')).filter(isShown).length, 1);
  assert(block.rect.w > 10 && block.rect.h > 12);
  const [editAt] = byteRange(crlf, expression);
  assert((await h.clickAt(block.rect.x + block.rect.w / 2, block.rect.y + block.rect.h / 2)).ok);
  const active = await editor(crlf);
  assert.equal(active.input.cursor_pos, editAt);
  await h.waitFor(async () => !await exists('textarea.inline-formula') || null, 10000);

  phase = 'End lands before CR and Right moves over the original CRLF as one grapheme';
  await press('end');
  const beforeCr = bytes(first);
  assert.equal((await editor(crlf)).input.cursor_pos, beforeCr);
  await press('right');
  assert.equal((await editor(crlf)).input.cursor_pos, beforeCr + 2);
  await visible('textarea.inline-formula');

  phase = 'source round trip, save and reopen retain all CRLF bytes';
  await chooseMode(true, active.node.id);
  await h.waitFor(async () => !await exists('textarea.inline-formula') || null, 10000);
  await editor(crlf);
  await chooseMode(false, active.node.id);
  await visible('textarea.inline-formula');
  await press('s', { cmd: true });
  await savedBody(file, crlf);
  await reopen(crlf, 'crlf-reopen');
  await visible('textarea.inline-formula');
  assert.equal(JSON.parse(await readFile(file, 'utf8')).body_md, crlf);
  console.log('PASS native inline CRLF: genuine stored CRLF, exact formula source click, End/Right at the real grapheme edge, styled and bidi literal fallback, source/preview and exact file round-trip.');
}

async function paste() {
  const prefixText = '保留正文\n\n';
  const selected = '待替换';
  const body = prefixText + selected;
  const converted = '**节点🪶**\n\n| 项目 | 值 |\n| --- | --- |\n| 带宽 | 42 |';
  phase = 'select the text replaced by an isolated rich paste';
  await type(body);
  for (const _ of selected) await press('left', { shift: true });
  const before = await editor(body);
  assert.equal(before.input.cursor_pos, bytes(prefixText));
  assert.equal(before.input.anchor, bytes(body));
  phase = 'real Cmd+V in the native editor uses the test-only in-memory HTML clipboard';
  // launch() requires positive evidence of an isolated native pasteboard.
  await visible('notes.format.bold');
  await press('v', { cmd: true });
  const expected = prefixText + converted;
  await editor(expected);
  assert.equal((await visible(editorId)).id, before.node.id);
  phase = 'one undo restores both original text and the reverse selection';
  await press('z', { cmd: true });
  const undone = (await editor(body)).input;
  assert.equal(undone.cursor_pos, before.input.cursor_pos);
  assert.equal(undone.anchor, before.input.anchor);
  await press('z', { cmd: true, shift: true });
  await editor(expected);
  await press('s', { cmd: true });
  await savedBody(await noteRecord(), expected);
  await reopen(expected);
  console.log('PASS native rich paste: isolated HTML shortcut, Chinese/emoji/bold/table conversion, one undo preserves the reverse selection, exact redo and reopen.');
}

async function plainCrlf() {
  const lf = 'abc\ndef\n';
  const crlf = 'abc\r\ndef\r\n';
  const merged = 'abcdef\r\n';
  phase = 'seed original CRLF without passing through native input normalization';
  await type(lf);
  await editor(lf);
  await press('s', { cmd: true });
  const record = await noteRecord();
  const initial = await savedBody(record, lf);
  await normalQuit();
  await writeFile(record, JSON.stringify({ ...initial, body_md: crlf }), { mode: 0o600 });
  await reopen(crlf, 'plain-crlf-open');

  for (const source of [false, true]) {
    const active = await editor(crlf);
    if (source) await chooseMode(true, active.node.id);
    phase = `CRLF End/Left/Right without a projected formula, source=${source}`;
    await press('up', { cmd: true });
    await press('end');
    assert.equal((await editor(crlf)).input.cursor_pos, 3, 'End must stop before CRLF');
    await press('right');
    assert.equal((await editor(crlf)).input.cursor_pos, 5, 'Right skips the whole CRLF');
    await press('left');
    assert.equal((await editor(crlf)).input.cursor_pos, 3, 'Left skips the whole CRLF');
    phase = `remove one CRLF through native keys and save exact bytes, source=${source}`;
    await press('forward_delete');
    await editor(merged);
    await press('s', { cmd: true });
    await savedBody(record, merged);
    await press('z', { cmd: true });
    assert.equal((await editor(crlf)).input.cursor_pos, 3, 'undo restores the valid caret and both bytes');
    await press('right');
    assert.equal((await editor(crlf)).input.cursor_pos, 5);
    await press('backspace');
    await editor(merged);
    await press('z', { cmd: true });
    assert.equal((await editor(crlf)).input.cursor_pos, 5);
    await press('s', { cmd: true });
    await savedBody(record, crlf);
  }
  await reopen(crlf, 'plain-crlf-reopen');
  console.log('PASS native plain CRLF: End and arrows never split the pair, forward/backward delete and undo in rich/source, exact save and restart.');
}

// A settled buffer alone cannot catch Markdown flicker. Inspect the actual
// native glyph-label row separately from its source, across caret repaints.
async function typing() {
  let active = await visible(editorId);
  let source = '', samples = 0;
  async function paint(label: string, duration = 0) {
    const start = performance.now();
    do {
      const surface = (await h.query(editorId)).find(n => isShown(n) && n.id === active.id);
      assert(surface, 'same mounted native editor');
      const labels = nodes(surface).filter(n => isShown(n) && n.text).map(n => n.text);
      assert(labels.includes(label), `painted ${JSON.stringify(labels)}, wanted ${JSON.stringify(label)}`);
      samples++;
      if (performance.now()-start < duration) await h.sleep(37);
    } while (performance.now()-start < duration);
  }
  phase = 'literal heading marker remains visible across both native caret-blink phases';
  await type('#'); source = '#';
  await editor(source);
  await paint('#', 1150);
  await type('#'); source += '#';
  await paint('##');
  await type(' '); source += ' ';
  await paint('## ');
  phase = 'marked native input, cancel, commit, and unchanged UTF-8 Markdown';
  assert((await h.imePreedit('ni', 2)).ok);
  await paint('## ni');
  await editor(source);
  assert((await h.imePreedit('', 0)).ok);
  await paint('## ');
  assert((await h.imePreedit('ni', 2)).ok);
  assert((await h.imeCommit('你')).ok);
  source += '你'; await paint('你');
  await type('好'); source += '好';
  await paint('你好', 1150);
  await editor(source);
  await press('z', {cmd:true}); await paint('你');
  await press('z', {cmd:true,shift:true}); await paint('你好');
  // Composing after a populated heading must preserve both Markdown
  // projection and native candidate-caret position.
  const caretBefore = (await editor(source)).input.cursor_rect;
  assert((await h.imePreedit('jie guo', 7)).ok);
  await paint('你好jie guo');
  const during = (await editor(source)).input.cursor_rect;
  assert(caretBefore && during && Math.abs(during.y - caretBefore.y) <= 1
    && Math.abs(during.h - caretBefore.h) <= 1 && during.x > caretBefore.x);
  assert((await h.imePreedit('', 0)).ok);
  await paint('你好');
  assert((await h.imePreedit('jie', 3)).ok);
  await paint('你好jie');
  assert((await h.imeCommit('结')).ok);
  source += '结';
  await paint('你好结');
  await press('s', {cmd:true});
  await savedBody(await noteRecord(),source);
  await reopen(source, 'typing-reopen');
  active = await visible(editorId);
  assert((await h.stats()).renderer_backend === 'metal', 'native Metal app baseline');
  phase = 'shared projection: list, task, quote, strong, emphasis, strike, code and link';
  const cases = [
    ['- 列表', '列表'],
    ['9. 有序', '有序'],
    ['- [x] 完成', '完成'],
    ['> 引用', '引用'],
    ['**加粗** 正文', '加粗 正文'],
    ['*斜体* 正文', '斜体 正文'],
    ['~~删除~~ 正文', '删除 正文'],
    ['`原样` 正文', '原样 正文'],
    ['[链接](https://example.com) 正文', '链接 正文'],
  ];
  for (const [raw, labelSuffix] of cases) {
    phase = 'rich preedit: ' + raw;
    await press('a', {cmd:true});
    await type(raw);
    await editor(raw);
    function accepts(label: string) { return label.endsWith(labelSuffix); }
    const surface = (await h.query(editorId)).find(n => isShown(n) && n.id === active.id);
    assert(surface);
    const baseline = nodes(surface).filter(n => isShown(n) && n.text).map(n => n.text).find(accepts);
    assert(baseline && (baseline !== raw || raw.startsWith('9. ') || raw.startsWith('> ')), `expected rich baseline for ${raw}, got ${baseline}`);
    assert((await h.imePreedit('ni', 2)).ok);
    await paint(baseline + 'ni');
    await editor(raw);
    assert((await h.imePreedit('', 0)).ok);
    await paint(baseline);
  }
  phase = 'fenced code keeps its native code row while composing';
  const fenced = '```sh\necho 结果\n```';
  await press('a', {cmd:true});
  await type(fenced);
  await editor(fenced);
  await press('up', {cmd:true});
  await press('down');
  await press('end');
  assert.equal((await editor(fenced)).input.cursor_pos, bytes('```sh\necho 结果'));
  await paint('echo 结果');
  const codeBefore = (await editor(fenced)).input.cursor_rect;
  assert((await h.imePreedit('ni', 2)).ok);
  await paint('echo 结果ni');
  const codeDuring = (await editor(fenced)).input.cursor_rect;
  assert(codeBefore && codeDuring && codeBefore.y === codeDuring.y && codeDuring.x > codeBefore.x);
  assert((await h.imePreedit('', 0)).ok);
  await paint('echo 结果');
  console.log(`PASS native Note typing: ${samples} painted-label samples; heading geometry, inline and block Markdown, cancellation, commit, undo/redo and exact save/reopen. Synthetic IME, not Apple Pinyin.`);
}

async function structure() {
  const quote = '> > 引用';
  const eol = '\r\n';
  const gap = eol + eol;
  const list = ['9. 本项', '10. 后项', '11. 后项二', '20. 保留断号'].join(eol);
  const renumbered = ['9. 本项', '10. ', '11. 后项', '12. 后项二', '20. 保留断号'].join(eol);
  const heading = ['# 本章', '## 1.9 上一节', '### 1.9.1 子节', '##'].join(eol);
  const original = quote + gap + list + gap + heading;
  const continued = quote + eol + '> > ' + gap + list + gap + heading;
  const outerOnly = quote + eol + '> ' + gap + list + gap + heading;
  const listed = quote + gap + renumbered + gap + heading;
  const final = listed + ' 1.10 ';
  phase = 'seed original mixed Markdown with exact CRLF';
  const initial = '结构键隔离正文';
  await type(initial);
  await editor(initial);
  await press('s', { cmd: true });
  const path = await noteRecord();
  const record = await savedBody(path, initial);
  await normalQuit();
  await writeFile(path, JSON.stringify({ ...record, body_md: original }), { mode: 0o600 });
  await reopen(original, 'structure-open');
  const active = await visible(editorId);

  phase = 'native Return continues nested quoting; repeated Return exits only the inner level';
  await press('up', { cmd: true });
  await press('end');
  assert.equal((await editor(original)).input.cursor_pos, bytes(quote));
  await press('return');
  assert.equal((await editor(continued)).input.cursor_pos, bytes(quote + eol + '> > '));
  await press('return');
  assert.equal((await editor(outerOnly)).input.cursor_pos, bytes(quote + eol + '> '));
  await press('z', { cmd: true });
  await editor(continued);
  await press('z', { cmd: true });
  await editor(original);

  phase = 'native Return adjusts only the consecutive following list items; undo once';
  await press('up', { cmd: true });
  await press('down');
  await press('down');
  await press('end');
  const listPosition = bytes(quote + gap + '9. 本项');
  assert.equal((await editor(original)).input.cursor_pos, listPosition);
  await press('return');
  assert.equal((await editor(listed)).input.cursor_pos, listPosition + bytes(eol + '10. '));
  await press('z', { cmd: true });
  assert.equal((await editor(original)).input.cursor_pos, listPosition);
  await press('z', { cmd: true, shift: true });
  await editor(listed);

  phase = 'ordinary native text input completes numbered heading; source stays literal';
  await press('down', { cmd: true });
  assert.equal((await editor(listed)).input.cursor_pos, bytes(listed));
  await type(' ');
  assert.equal((await editor(final)).input.cursor_pos, bytes(final));
  await chooseMode(true, active.id);
  await editor(final);
  await press('z', { cmd: true });
  assert.equal((await editor(listed)).input.cursor_pos, bytes(listed));
  await type(' ');
  await editor(listed + ' ');
  await press('z', { cmd: true });
  await editor(listed);
  await chooseMode(false, active.id);
  await type(' ');
  await editor(final);
  await press('s', { cmd: true });
  await savedBody(path, final);
  await reopen(final, 'structure-reopen');
  console.log('PASS native structure: CRLF quote continuation and exit, consecutive list renumber as one undo, numbered heading, literal source, exact persisted Markdown.');
}

async function mermaid() {
  const diagram = ['```mermaid', 'flowchart LR', '  A(开始) -->|正常| B{核验}',
    '  B -. 重试 .-> A', '  B --- C((完成))', '  C --> D[生成校验报告] --> E[归档任务及结果]', '```'].join('\n');
  const blocked = ['```mermaid', 'graph LR', 'A-->B', 'click A "https://example.invalid"', '```'].join('\n');
  const nested = ['> ```mermaid', '> graph LR', '> A[引用里的字节] --> B', '> ```'].join('\n');
  const original = ['原生中文流程\n', diagram, blocked, nested, '后记。'].join('\n\n');
  await type(original);
  const first = await editor(original);
  phase = 'the closed, top-level Chinese flowchart uses one native vector block';
  const graph = await visible('textarea.native-block');
  const painted = { w: graph.rect.w, h: graph.rect.h };
  assert(painted.w > 440 && painted.h > 90, 'real logical diagram bounds');
  assert.equal((await h.stats()).renderer_backend, 'metal');
  assert.equal((await h.query('textarea.native-block')).filter(isShown).length, 1, 'blocked click and nested flowchart are literal');
  const [start] = byteRange(original, 'flowchart LR');
  const edited = original.replace('flowchart LR', '序flowchart LR');

  phase = 'click and synthetic IME edit the exact original UTF-8 on the same canvas';
  assert((await h.clickAt(graph.rect.x + graph.rect.w / 2, graph.rect.y + graph.rect.h / 2)).ok);
  await h.waitFor(async () => !await exists('textarea.native-block') || null, 10000);
  const opened = await editor(original);
  assert.equal(opened.node.id, first.node.id);
  assert.equal(opened.input.cursor_pos, start);
  assert.equal(opened.input.anchor, start);
  assert((await h.imePreedit('xu', 2)).ok);
  await h.waitFor(async () => {
    const state = (await editor(original)).input;
    return state.ime_phase === 'composing' && state.ime_preedit_len === 2 ? state : null;
  }, 10000);
  assert(!await exists('textarea.native-block'));
  assert((await h.imeCommit('序')).ok);
  await editor(edited);
  await press('z', { cmd: true });
  await editor(original);
  await press('up', { cmd: true });
  await visible('textarea.native-block');

  phase = 'Source switches without reconstruction; narrow native window displays literal Markdown';
  await chooseMode(true, first.node.id);
  await h.waitFor(async () => !await exists('textarea.native-block') || null, 10000);
  await editor(original);
  await chooseMode(false, first.node.id);
  await visible('textarea.native-block');
  assert((await h.resizeWindow(720, 760)).ok);
  await h.waitFor(async () => {
    const current = await editor(original);
    return current.node.rect.w < painted.w && !await exists('textarea.native-block') ? current : null;
  }, 10000);
  assert((await h.resizeWindow(1440, 900)).ok);
  assert.equal((await visible('textarea.native-block')).rect.w, painted.w);

  phase = 'save and reopen into a quiet fresh process without a force paint or input';
  await press('s', { cmd: true });
  await savedBody(await noteRecord(), original);
  await reopen(original, 'mermaid-reopen');
  const reopened = await visible('textarea.native-block');
  assert.equal(reopened.rect.w, painted.w);
  assert.equal(reopened.rect.h, painted.h);
  assert.equal((await h.query('textarea.native-block')).filter(isShown).length, 1);
  const before = (await h.stats()).frame_count;
  await h.sleep(1350);
  const after = (await h.stats()).frame_count;
  assert(after - before <= 5, `stable preview scheduled too many idle frames (${after - before})`);
  await editor(original);
  console.log(`PASS native Mermaid subset: Chinese Metal vector, original byte/IME/undo, narrow raw, same-editor Source and idle reopen; ${after - before} frames in 1350ms with edit focus.`);
}


async function codeBlocks() {
  phase = 'bare h3 Return renders and starts a numbered section';
  await type('###'); await press('return'); await editor('### 1. ');
  await type('准备'); await press('return');
  await press('a', {cmd:true});
  await type('```shell'); await press('return');
  await editor('```shell\n\n```\n');
  assert(nodeText(await visible('notes.code.language')).includes('shell'), 'automatic empty fence already has its code header');
  await type('echo 你好');
  const source = '```shell\necho 你好\n```\n';
  await editor(source);
  assert(nodeText(await visible('notes.code.language')).includes('shell'));
  await press('down', {cmd:true}); await press('up'); await press('home');
  const closing = await editor(source);
  assert.equal(closing.input.cursor_pos, bytes('```shell\necho 你好\n'));
  assert(closing.input.cursor_rect.h > 10, 'closing fence has editable caret height');
  assert((await h.imePreedit('ni', 2)).ok);
  await editor(source);
  assert((await h.imePreedit('', 0)).ok);
  await press('up'); await press('end');
  const expanded = await visible('notes.code.header');
  const body = await editor(source);
  assert(body.input.cursor_rect.x + body.input.cursor_rect.w < body.node.rect.x + body.node.rect.w - 10, 'caret avoids overlay scrollbar');
  await click('notes.code.block.wrap');
  await editor(source);
  await click('notes.code.block.copy');
  assert(!await exists('notes.save.error'), 'private clipboard copy succeeds');
  const evidence = process.env.ZW_NOTES_EVIDENCE_DIR;
  if (evidence) {
    await mkdir(evidence, {recursive:true});
    assert((await h.screenshot(join(evidence, 'notes-code-expanded.png'))).ok);
  }
  await click('notes.code.block.fold');
  await h.waitFor(async () => {
    const root = (await h.query(editorId)).find(isShown);
    return root && !nodeText(root).includes('echo 你好') || null;
  }, 10000);
  await editor(source);
  const collapsed = await visible('notes.code.header');
  assert.equal(collapsed.rect.y, expanded.rect.y);
  if (evidence) assert((await h.screenshot(join(evidence, 'notes-code-collapsed.png'))).ok);
  await click('notes.code.block.fold');
  await h.waitFor(async () => nodeText((await h.query(editorId)).find(isShown)).includes('echo 你好') || null, 10000);
  await click(editorId);
  await press('s', {cmd:true}); await savedBody(await noteRecord(), source);
  await normalQuit(); await launch('restore-last-document'); await openNotes();
  await visible(editorId);
  assert(!await exists('notes.document.empty'), 'restart restores last document without another selection');
  await editor(source);
  await press('down'); await press('end');
  assert(nodeText(await visible('notes.code.language')).includes('shell'));
  phase = 'typed middle fence closes before existing sections and another code block';
  const before = '# 已有章节\n\n\n### 2.4.2 单机测试后RAS\n\n```shell\necho old\n```\n后记';
  await press('a', {cmd:true}); await type(before);
  await press('up', {cmd:true}); await press('down'); await press('down'); await press('home');
  assert.equal((await editor(before)).input.cursor_pos, bytes('# 已有章节\n\n'));
  for (const char of '```txt') { await type(char); await h.inputState(editorId); }
  const authored = '# 已有章节\n\n```txt\n### 2.4.2 单机测试后RAS\n\n```shell\necho old\n```\n后记';
  await editor(authored); await press('return');
  const closed = '# 已有章节\n\n```txt\n\n```\n\n### 2.4.2 单机测试后RAS\n\n```shell\necho old\n```\n后记';
  await editor(closed);
  await h.waitFor(async () => {
    const painted = nodes(await visible(editorId)).filter(isShown).map(node => node.text ?? '').join('');
    return painted.includes('2.4.2 单机测试后RAS') && !painted.includes('### 2.4.2') || null;
  }, 10000);
  await press('z', {cmd:true}); await editor(authored);
  await press('z', {cmd:true,shift:true}); await editor(closed);
  await press('s', {cmd:true}); await savedBody(await noteRecord(), closed);
  if (evidence) assert((await h.screenshot(join(evidence, 'notes-code-middle-insert.png'))).ok);
  console.log('PASS native Note code blocks: bare h3 Return numbering, automatic shell fence, independent txt fence inserted before existing sections, one undo/redo, language, copy, wrap, collapse/expand, scrollbar gutter and automatic last-document restore.');
}

try {
  await verifyNativeHomeBeforeLaunch();
  await mkdir(data, { mode: 0o700 });
  await mkdir(shell, { mode: 0o700 });
  await mkdir(join(data, 'credentials'), { mode: 0o700 });
  await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[updates]\nauto_check=false\n');
  await writeFile(join(shell, '.zshrc'), "PS1='isolated-notes%# '\n");
  if (mode === 'panel' || pinyinFixture || mode === 'input-gate') {
    execFileSync('/usr/bin/xcrun', ['clang','-fobjc-arc','-framework','AppKit','-framework','Carbon','-framework','ApplicationServices',
      resolve('e2e/notes_pinyin_probe.m'),'-o',systemDriver], { timeout: 30000 });
  }
  if (pinyinFixture || (mode==='input-gate' && process.env.ZW_NOTES_GATE_UNBUNDLED!=='1')) await makeInputBundle();
  if (mode === 'pinyin') {
    const current=observeDesktop();
    formerFront={front:current.front,frontWindow:current.frontWindow};
    assert(current.front>0 && current.source==='com.apple.inputmethod.SCIM.ITABC','preselect Apple Pinyin before consenting; never change it programmatically');
  }
  phase = 'launch isolated native app';
  await launch('initial');
  await freshNote();
  await ({ core, save, float, panel, pinyin, 'pinyin-stage':pinyinStage, 'input-gate':inputGate, table, 'table-pending': tablePending, wide, paste, compose, formula, inline, 'inline-crlf': inlineCrlf, 'plain-crlf': plainCrlf, structure, typing, mermaid, 'code-blocks': codeBlocks })[mode]();
  await normalQuit();
} catch (err) {
  const details: Array<[string, string[]]> = [];
  if (pinyinFixture && processState) {
    const child=processState.child;
    details.push(['isolated process',[JSON.stringify({pid:child.pid,code:child.exitCode,signal:child.signalCode})]]);
    details.push(['observed AppKit events',[inputObservations.trim()]]);
  }
  if (processState && processState.child.exitCode == null && processState.child.signalCode == null) {
    for (const id of pinyinFixture ? [] : ['notes.workspace', editorId, 'notes.floating', 'notes.document.empty', 'notes.title', 'notes.save.error']) {
      const states = await h.query(id).catch(() => []);
      details.push([id, states.filter(isShown).map(node => nodeText(node).slice(0, 160))]);
    }
    if (pinyinFixture || mode==='input-gate') {
      const state=await h.inputState(editorId).catch(()=>null);
      details.push(['native input trace',[JSON.stringify({state:state && {bodyLength:state.buffer_len, isExpectedSample:state.buffer==='你好',preedit:state.ime_preedit_len,phase:state.ime_phase}, observed:inputObservations.trim()})]]);
    }
    if (mode === 'wide' || mode === 'compose') {
      const cells = await h.query('textarea.cell').catch(() => []);
      details.push(['native cells', cells.filter(isShown).slice(0, 70).map(node => `${nodeText(node).trim()}:${node.rect.x},${node.rect.y}`)]);
      const active = (await h.query(editorId).catch(() => [])).find(isShown);
      if (active) details.push(['editor rect', [JSON.stringify(active.rect)]]);
      const input = await h.inputState(editorId).catch(() => null);
      if (input) details.push(['input state', [JSON.stringify({ length: input.buffer_len, cursor: input.cursor_pos, focus: await h.focused().catch(() => null) })]]);
    }
  }
  throw new Error(JSON.stringify({ mode, phase, error: String(err), details }) + '\n' + log, { cause: err });
} finally {
  if (processState) {
    const { child, exit } = processState;
    if (child.exitCode == null && child.signalCode == null) child.kill('SIGTERM');
    await Promise.race([exit.catch(() => {}), h.sleep(5000)]);
    if (child.exitCode == null && child.signalCode == null) {
      child.kill('SIGKILL');
      await exit.catch(() => {});
    }
  }
  try {
    if (formerFront) {
      let after;
      for(let i=0;i<8;++i) {
        try { after=observeDesktop(1200); } catch { continue; }
        if(after.front===formerFront.front && after.frontWindow===formerFront.frontWindow) break;
        await new Promise(r=>setTimeout(r,70));
      }
      console.log('Original foreground app/window restored by macOS:',after?.front===formerFront.front && after?.frontWindow===formerFront.frontWindow);
    }
  } finally { await rm(root, { recursive: true, force: true }); }
}
