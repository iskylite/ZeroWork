/**
 * Native long-Note input stability, using an owned test-mode binary and home.
 *   node e2e/notes_input_stability_native.ts <build-prefix> <evidence-dir>
 *
 * Saves consecutive full native PNGs and samples glyph rows, editor identity,
 * scroll and caret geometry around typing, deletion and synthetic IME. A
 * supplemental 60 fps MP4 is retained, but its Metal body capture was black in
 * baseline and is not accepted as visual evidence. This does not test an
 * installed Chinese input method.
 * No installed app, real account, system clipboard or user Note is touched.
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, readFile, readdir, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.argv[2]);
const out = resolve(process.argv[3]);
assert(!process.env.ZENIT_E2E_HTTP_JOB_ID, 'This suite owns a local native file-RPC fixture');
await mkdir(out, { recursive: false });
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-note-input-stability-')));
const data = join(root, 'data'), shell = join(root, 'shell');
await mkdir(data, { mode: 0o700 });
await mkdir(shell, { mode: 0o700 });
await mkdir(join(data, 'credentials'), { mode: 0o700 });
await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[updates]\nauto_check=false\n');
await writeFile(join(shell, '.zshrc'), "PS1='isolated-notes%# '\n");
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const editorId = 'notes.editor.active';
const fixtureHome = { HOME: root, CFFIXED_USER_HOME: root };
const shown = (n: any) => n?.rect?.w > 0 && n.rect.h > 0 && n.visible !== false && !n.hidden && (n.effective_opacity ?? n.opacity ?? 1) > 0;
const flatten = (n: any): any[] => Array.isArray(n) ? n.flatMap(flatten) : n && typeof n === 'object' ? [n, ...flatten(n.children ?? [])] : [];
const text = (n: any) => flatten(n).map(v => v.text ?? '').join('');
const bytes = Buffer.byteLength;
const sleep = (ms: number) => new Promise(resolve => setTimeout(resolve, ms));
let app: ChildProcess | undefined, appExit: Promise<void> | undefined, log = '', phase = 'prepare';
let recording = false;
const issues: any[] = [];
const report: any = { status: 'running', scope: 'Owned local Metal app, isolated home/data/file RPC, private clipboard; synthetic IME only', prefix, samples: [], actions: [], captures: [], row_identity_changes: [], recording_visual_evidence: 'Supplemental only: this Harness Metal recorder produced black body frames in baseline. Full native PNG sequences provide body visual evidence.' };

// The ordinary Harness client polls at 20 ms. A private 2 ms reader reduces
// observation gaps without changing the app or adding a second RPC service.
async function fastRequest(method: string, path: string, body?: object): Promise<any> {
  const rpc = process.env.ZENIT_E2E_FILE_RPC_DIR!;
  const id = randomUUID(), req = join(rpc, `req-${id}.json`), res = join(rpc, `res-${id}.json`);
  await writeFile(req + '.tmp', JSON.stringify({ method, path, body_json: body ? JSON.stringify(body) : '' }));
  await rename(req + '.tmp', req);
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    let value: string;
    try { value = await readFile(res, 'utf8'); } catch (error: any) {
      if (error.code !== 'ENOENT') throw error;
      await sleep(2); continue;
    }
    await Promise.all([rm(req, { force: true }), rm(res, { force: true })]);
    const parsed = JSON.parse(value);
    assert(parsed && typeof parsed === 'object', 'complete native RPC response');
    assert(!parsed.error, `${path}: ${parsed.error}`);
    return parsed;
  }
  await rm(req, { force: true });
  throw new Error(`Owned native RPC timed out: ${path}`);
}
const visible = async (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, 15000);
async function click(id: string) { const n = await visible(id); assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok); }
async function key(name: string, mods?: any) { assert((await h.key(name, mods)).ok); }
async function type(value: string) { assert((await h.type_(value)).ok); }
async function isolatedUpdater() {
  const path = join(root, 'Library', 'Application Support', 'com.zerowork.updater');
  const scopes = (await readdir(path, { withFileTypes: true })).filter(v => v.isDirectory());
  assert.equal(scopes.length, 1);
  await assert.rejects(stat(join(path, scopes[0].name, 'check.json')), { code: 'ENOENT' });
}
async function launch(label: string) {
  phase = 'launch ' + label;
  const rpc = join(root, 'rpc-' + label); await mkdir(rpc, { mode: 0o700 });
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  log = '';
  app = spawn(join(prefix, 'bin/zerowork'), [], {
    cwd: root,
    env: { ...process.env, ...fixtureHome, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0', ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZENIT_E2E_ISOLATE_KEYBOARD: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', ZW_TEST_NOTES_CLIPBOARD: 'rich-table', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '', ZDOTDIR: shell },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  app.stderr?.on('data', data => { log = (log + String(data)).slice(-16000); });
  appExit = new Promise<void>((resolve, reject) => { app!.once('close', () => resolve()); app!.once('error', reject); });
  void appExit.catch(() => {});
  await h.waitForServerReady(45000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
  await h.waitFor(async () => log.includes('ZW_TEST_NOTES_CLIPBOARD_PRIVATE') || null, 5000);
  await isolatedUpdater();
  assert((await h.resizeWindow(1440, 900)).ok);
  report.pids ??= []; report.pids.push(app.pid);
}
async function quit() {
  if (!app) return;
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  const deadline = Date.now() + 15000;
  while (app.exitCode === null && app.signalCode === null && Date.now() < deadline) {
    for (const id of ['local.close.accept', 'session.close.accept']) {
      try { if ((await h.query(id)).some(shown)) await click(id); } catch { /* RPC may already be gone. */ }
    }
    await Promise.race([appExit!, sleep(50)]);
  }
  assert.equal(app.exitCode, 0, 'owned app quits normally');
  assert.equal(app.signalCode, null);
  await isolatedUpdater();
  app = undefined;
}
async function openNotes() { await click('toolbar.new_session'); await click('session.menu.notes'); await visible('notes.workspace'); }
async function createObject(name: string, document = false) {
  if (document) {
    const row = await visible('notes.directory.row');
    assert((await h.mouseMove(row.rect.x + row.rect.w / 2, row.rect.y + row.rect.h / 2)).ok);
    await click('notes.directory.add-document');
  } else await click('notes.directory.add');
  await click('notes.directory.name'); await type(name); await click('notes.directory.confirm');
  await h.waitFor(async () => !(await h.query('notes.directory.name')).some(shown) || null, 10000);
}
async function notePath() {
  const libraries = join(data, 'notes/libraries');
  const dirs = (await readdir(libraries, { withFileTypes: true })).filter(v => v.isDirectory()); assert.equal(dirs.length, 1);
  const docs = join(libraries, dirs[0].name, 'documents');
  const files = (await readdir(docs)).filter(v => /^[0-9a-f]{32}\.json$/.test(v)); assert.equal(files.length, 1);
  return join(docs, files[0]);
}

const section = (i: number) => {
  const n = String(i).padStart(4, '0');
  return `## 稳定标题${n}\n\n输入目标${n}：这里保留 **粗体强调** 和普通文字。\n\n- 列表哨兵${n}甲\n- 列表哨兵${n}乙\n\n\`\`\`shell\nprintf '代码哨兵${n}'\n\`\`\`\n\n### 下方章节${n}\n\n保留哨兵${n}：这里的内容与位置应保持稳定。\n\n`;
};
let source = '# 输入稳定性长文档\n\n' + Array.from({ length: 144 }, (_, i) => section(i)).join('');
assert(bytes(source) > 32 * 1024, 'fixture exercises async grammar');
const marker = /(稳定标题|列表哨兵|代码哨兵|下方章节|保留哨兵)\d{4}[甲乙]?/;
let expectedCursor = 0;

async function snapshot(label: string) {
  const started = performance.now();
  const [surfaces, stats] = await Promise.all([
    fastRequest('POST', '/query', { test_id: editorId }),
    fastRequest('POST', '/stats', {}),
  ]);
  const surface = surfaces.find(shown);
  assert(surface, 'native editor stays mounted');
  const all = flatten(surface);
  const rows = all.filter(n => shown(n) && n.text).map(n => ({ id: n.id, text: n.text, rect: n.rect }));
  // Long-buffer /input_state has a 4 KB response buffer in this Harness.
  // Read actual native tree geometry instead of parsing a truncated response.
  const caret = all.find(n => n.rect?.w === 1 && n.rect.h > 10 && !n.text && !n.children?.length);
  const scroll = all.find(n => n.tag === 'scroll');
  const content = scroll?.children?.find((n: any) => n.children?.some((v: any) => v.children?.some((w: any) => w.text || w.children?.some((x: any) => x.text)))) ?? scroll?.children?.[0];
  assert(caret && scroll && content, 'real native caret and scroll content are present in the editor tree');
  const value = { label, ms: performance.now(), request_ms: performance.now() - started, frame: stats.frame_count, editor_id: surface.id, rect: surface.rect, expected_cursor: expectedCursor, input: { geometry_source: 'native query tree', cursor_rect: caret?.rect, caret_id: caret?.id, scroll_y: -(content?.translate_y ?? 0), scroll_content_id: content?.id, scroll_content_height: content?.rect?.h, node_count: all.length }, rows };
  report.samples.push(value);
  return value;
}
async function capture(name: string, observedFrame?: number) {
  const start = performance.now(), path = join(out, name + '.png');
  assert((await fastRequest('POST', '/screenshot', { path })).ok);
  report.captures.push({ name, path, requested_ms: start, completed_ms: performance.now(), preceding_observed_frame: observedFrame });
}
function compare(baseline: any, sample: any, refs: any[], action: string, structural = false) {
  const add = (kind: string, detail: any) => issues.push({ action, kind, frame: sample.frame, ms: sample.ms, ...detail });
  if (sample.editor_id !== baseline.editor_id) add('editor-replaced', {});
  if (!structural && Math.abs((sample.input.scroll_content_height ?? 0) - (baseline.input.scroll_content_height ?? 0)) > 1) add('document-height-jump', { before: baseline.input.scroll_content_height, after: sample.input.scroll_content_height });
  if (!structural && Math.abs((sample.input.scroll_y ?? 0) - (baseline.input.scroll_y ?? 0)) > 1) add('scroll-jump', { before: baseline.input.scroll_y, after: sample.input.scroll_y });
  const a = baseline.input.cursor_rect, b = sample.input.cursor_rect;
  if (!structural && a && b && (Math.abs(a.y - b.y) > 1 || Math.abs(a.h - b.h) > 1)) add('caret-jump', { before: a, after: b });
  for (const ref of refs) {
    const row = sample.rows.find((n: any) => n.text.match(marker)?.[0] === ref.key);
    if (!row) { add('unchanged-row-disappeared', { key: ref.key }); continue; }
    if (row.id !== ref.id) report.row_identity_changes.push({ action, key: ref.key, frame: sample.frame, before: ref.id, after: row.id });
    if (row.text !== ref.text) add('unchanged-projection-changed', { key: ref.key, before: ref.text, after: row.text });
    if ((!structural && Math.abs(row.rect.y - ref.rect.y) > 1) || Math.abs(row.rect.h - ref.rect.h) > 1) add('unchanged-row-jump', { key: ref.key, before: ref.rect, after: row.rect });
  }
}
function compareStructural(baseline: any, samples: any[], refs: any[], action: string, direction: number) {
  const last = samples.at(-1), lineHeight = baseline.input.cursor_rect.h + 2;
  for (const ref of refs) {
    const end = last.rows.find((n: any) => n.text.match(marker)?.[0] === ref.key);
    if (!end) continue;
    const expected = ref.rect.y > baseline.input.cursor_rect.y + 1 ? direction * lineHeight : 0;
    const final = end.rect.y - ref.rect.y;
    if (Math.abs(final - expected) > 1) issues.push({ action, kind: 'structural-final-shift', key: ref.key, expected, actual: final });
    let landed = false;
    for (const sample of samples) {
      const row = sample.rows.find((n: any) => n.text.match(marker)?.[0] === ref.key);
      if (!row) continue;
      const delta = row.rect.y - ref.rect.y;
      const atBefore = Math.abs(delta) <= 1, atFinal = Math.abs(delta - final) <= 1;
      if (!atBefore && !atFinal) issues.push({ action, kind: 'structural-interim-jump', key: ref.key, frame: sample.frame, delta, final });
      if (Math.abs(final) > 1 && landed && atBefore) issues.push({ action, kind: 'structural-shift-reverted', key: ref.key, frame: sample.frame, final });
      if (atFinal && Math.abs(final) > 1) landed = true;
    }
  }
}
function compareRoundTrip(baseline: any, samples: any[], refs: any[], action: string) {
  const pitch = baseline.input.cursor_rect.h + 2;
  for (const ref of refs) {
    const inserted = ref.rect.y > baseline.input.cursor_rect.y + 1 ? pitch : 0;
    let transitions = 0, previous = 0;
    for (const sample of samples) {
      const row = sample.rows.find((n: any) => n.text.match(marker)?.[0] === ref.key);
      if (!row) continue;
      const delta = row.rect.y - ref.rect.y;
      if (Math.abs(delta) > 1 && Math.abs(delta - inserted) > 1) issues.push({ action, kind: 'rapid-cross-line-jump', key: ref.key, frame: sample.frame, delta, allowed: [0, inserted] });
      const state = Math.abs(delta) <= 1 ? 0 : 1;
      if (state !== previous) transitions++;
      previous = state;
    }
    if (previous !== 0 || transitions > 2) issues.push({ action, kind: 'rapid-cross-line-unsettled', key: ref.key, final_state: previous, transitions });
  }
}
async function exercise(label: string, kind: 'plain' | 'list' | 'code' = 'plain', unwrapped = false) {
  phase = label + ': select physical text row';
  await sleep(550);
  const surface = await visible(editorId), r = surface.rect;
  const pattern = kind === 'plain' ? /^输入目标\d{4}/ : kind === 'list' ? /列表哨兵\d{4}甲/ : /代码哨兵\d{4}/;
  const target = flatten(surface).find(n => shown(n) && pattern.test(n.text ?? '') && n.rect.y > r.y + 25 && n.rect.y + n.rect.h < r.y + r.h - 40);
  assert(target, 'a real visible plain paragraph is available for editing');
  if (unwrapped) {
    const headers = (await h.query('notes.code.header')).filter((n: any) => shown(n) && n.rect.y <= target.rect.y && target.rect.y - n.rect.y < 55).sort((a: any, b: any) => b.rect.y - a.rect.y);
    const button = flatten(headers[0]).find(n => shown(n) && n.test_id === 'notes.code.block.wrap');
    assert(button, 'the real code-header wrap control belongs to the edited block');
    assert((await h.clickAt(button.rect.x + button.rect.w / 2, button.rect.y + button.rect.h / 2)).ok);
    await sleep(250);
  }
  assert((await h.clickAt(target.rect.x + 80, target.rect.y + target.rect.h / 2)).ok); await key('end');
  const targetName = target.text.match(kind === 'plain' ? /^输入目标\d{4}/ : kind === 'list' ? /列表哨兵\d{4}甲/ : /代码哨兵\d{4}/)[0];
  const targetOffset = source.indexOf(targetName);
  assert(targetOffset >= 0);
  expectedCursor = bytes(source.slice(0, source.indexOf('\n', targetOffset)));
  const codePrefix = kind === 'code' ? source.slice(source.lastIndexOf('\n', targetOffset) + 1, source.indexOf('\n', targetOffset)) : null;
  await sleep(300);
  const initial = await snapshot(label + ':baseline');
  assert(initial.input.cursor_rect && initial.input.cursor_rect.h > 10);
  const referenceRows = (sample: any) => sample.rows.filter((n: any) => marker.test(n.text) && !n.text.includes(targetName) && n.rect.y > sample.rect.y + 30 && n.rect.y + n.rect.h < sample.rect.y + sample.rect.h - 60).map((n: any) => ({ ...n, key: n.text.match(marker)[0] }));
  const refs = referenceRows(initial);
  assert(refs.length >= 4, 'multiple unchanged heading/list/code/paragraph witnesses stay in the viewport');
  const codeHeader = (await h.query('notes.code.header')).find(shown);
  report.actions.push({ label, target: target.text, baseline_frame: initial.frame, references: refs, code_header: codeHeader?.rect });
  await h.trackStart('notes.code.header');
  const actions = [
    { name: 'ascii-type', run: () => fastRequest('POST', '/text_input', { text: 'x' }), insert: 'x' },
    { name: 'backspace', run: () => fastRequest('POST', '/key_down', { key: 'backspace' }), remove: 1 },
    { name: 'preedit-start', run: () => fastRequest('POST', '/ime_preedit', { text: 'ni', cursor_utf8_offset: 2 }), preedit: 'ni' },
    { name: 'preedit-update', run: () => fastRequest('POST', '/ime_preedit', { text: 'ni hao', cursor_utf8_offset: 6 }), preedit: 'ni hao' },
    { name: 'ime-commit', run: () => fastRequest('POST', '/ime_commit', { text: '你好' }), insert: '你好' },
    { name: 'delete-chinese', run: () => fastRequest('POST', '/key_down', { key: 'backspace' }), remove: bytes('好') },
    { name: 'type-chinese', run: () => fastRequest('POST', '/text_input', { text: '好' }), insert: '好' },
    { name: 'ordinary-dash', run: () => fastRequest('POST', '/text_input', { text: '-' }), insert: '-' },
    { name: 'ordinary-asterisk', run: () => fastRequest('POST', '/text_input', { text: '*' }), insert: '*' },
    { name: 'rapid-multibyte', run: async () => { for (const value of ['a', '甲', 'b', '乙', 'c', '丙']) assert((await fastRequest('POST', '/text_input', { text: value })).ok); return { ok: true }; }, insert: 'a甲b乙c丙' },
    ...(kind === 'plain' ? [
      { name: 'return', run: () => fastRequest('POST', '/key_down', { key: 'return' }), insert: '\n', shift: 1 },
      { name: 'join-backspace', run: () => fastRequest('POST', '/key_down', { key: 'backspace' }), remove: 1, shift: -1 },
      { name: 'rapid-cross-line', run: async () => {
        assert((await fastRequest('POST', '/key_down', { key: 'return' })).ok);
        assert((await fastRequest('POST', '/text_input', { text: '临时' })).ok);
        for (let i = 0; i < 3; i++) assert((await fastRequest('POST', '/key_down', { key: 'backspace' })).ok);
        return { ok: true };
      }, round_trip: true },
    ] : []),
  ];
  for (const action of actions) {
    phase = label + ':' + action.name;
    const baseline = await snapshot(phase + ':before');
    const currentRefs = referenceRows(baseline);
    const continuousPng = ['ascii-type', 'backspace', 'ime-commit', 'rapid-multibyte', 'return', 'join-backspace', 'rapid-cross-line'].includes(action.name);
    if (continuousPng) await capture(phase.replace(':', '-') + '-before', baseline.frame);
    const cursor = expectedCursor;
    if ('insert' in action) source = Buffer.concat([Buffer.from(source).subarray(0, cursor), Buffer.from(action.insert!), Buffer.from(source).subarray(cursor)]).toString();
    if ('remove' in action) source = Buffer.concat([Buffer.from(source).subarray(0, cursor - action.remove!), Buffer.from(source).subarray(cursor)]).toString();
    if ('insert' in action) expectedCursor += bytes(action.insert!);
    if ('remove' in action) expectedCursor -= action.remove!;
    const start = performance.now();
    let finished = false;
    let acceptedAt = Number.POSITIVE_INFINITY;
    const running = action.run().then(result => { assert(result.ok); }).finally(() => { finished = true; acceptedAt = performance.now(); });
    void running.catch(() => {});
    const samples: any[] = [];
    do {
      const sample = await snapshot(phase); samples.push(sample);
      compare(baseline, sample, currentRefs, phase, 'shift' in action || 'round_trip' in action);
      if (codePrefix && !sample.rows.some((n: any) => n.text.startsWith(codePrefix))) issues.push({ action: phase, kind: 'existing-code-prefix-disappeared', frame: sample.frame, expected_prefix: codePrefix, actual: sample.rows.filter((n: any) => n.text.includes(targetName)).map((n: any) => n.text) });
      if (continuousPng && samples.length <= 3) await capture(phase.replace(':', '-') + '-during-' + samples.length, sample.frame);
    } while (!finished || performance.now() - acceptedAt < 310);
    await running;
    if ('preedit' in action) {
      const last = samples.at(-1);
      if (!last.rows.some((n: any) => n.text.includes(targetName) && n.text.endsWith(action.preedit))) issues.push({ action: phase, kind: 'preedit-not-painted', expected: action.preedit });
      if (!(last.input.cursor_rect.x > baseline.input.cursor_rect.x)) issues.push({ action: phase, kind: 'preedit-caret-not-advanced', before: baseline.input.cursor_rect, after: last.input.cursor_rect });
    }
    if ('shift' in action) compareStructural(baseline, samples, currentRefs, phase, action.shift!);
    if ('round_trip' in action) compareRoundTrip(baseline, samples, currentRefs, phase);
    await capture(phase.replace(':', '-') + '-settled', samples.at(-1)?.frame);
    report.actions.push({ action: phase, start_ms: start, samples: samples.length, frames: [...new Set(samples.map(v => v.frame))], duration_ms: performance.now() - start, expected_cursor: expectedCursor });
  }
  const headerFrames = await h.trackStop();
  const firstHeader = headerFrames.find((sample: any) => sample.found);
  assert(firstHeader, 'a visible native code header is observed per submitted frame');
  for (const frame of headerFrames) {
    if (!frame.found) { issues.push({ action: label, kind: 'native-header-frame-missing', frame }); continue; }
    const sameY = Math.abs(frame.y - firstHeader.y) <= 1;
    const addedLineY = kind === 'plain' && Math.abs(frame.y - firstHeader.y - initial.input.cursor_rect.h - 2) <= 1;
    if ((!sameY && !addedLineY) || Math.abs(frame.x - firstHeader.x) > 1 || Math.abs(frame.w - firstHeader.w) > 1 || Math.abs(frame.h - firstHeader.h) > 1) issues.push({ action: label, kind: 'native-header-frame-jump', before: firstHeader, after: frame });
  }
  report.actions.push({ label, code_header_frames: headerFrames });
  phase = label + ': save canonical body and undo/redo';
  await key('s', { cmd: true });
  await h.waitFor(async () => JSON.parse(await readFile(await notePath(), 'utf8')).body_md === source || null, 12000);
  await key('z', { cmd: true }); await key('s', { cmd: true });
  await h.waitFor(async () => JSON.parse(await readFile(await notePath(), 'utf8')).body_md !== source || null, 12000);
  await key('z', { cmd: true, shift: true }); await key('s', { cmd: true });
  await h.waitFor(async () => JSON.parse(await readFile(await notePath(), 'utf8')).body_md === source || null, 12000);
  report.actions.push({ verification: label, saved_bytes: bytes(source), undo_redo: true });
}

try {
  const home = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())'], { encoding: 'utf8', env: { ...process.env, ...fixtureHome }, timeout: 5000 }).trim();
  assert.equal(await realpath(home), root, 'Foundation updater home is isolated');
  report.binary_sha256 = createHash('sha256').update(await readFile(join(prefix, 'bin/zerowork'))).digest('hex');
  report.source_bytes = bytes(source); report.source_lines = source.split('\n').length;
  await writeFile(join(out, 'fixture.md'), source);
  await launch('create'); await openNotes(); await createObject('输入稳定性隔离库'); await createObject('长文档输入验收', true);
  await visible(editorId); await type('seed'); await key('s', { cmd: true });
  const path = await notePath();
  const record = await h.waitFor(async () => { const value = JSON.parse(await readFile(path, 'utf8')); return value.body_md === 'seed' ? value : null; }, 12000);
  await quit(); await writeFile(path, JSON.stringify({ ...record, body_md: source }), { mode: 0o600 });
  await launch('long'); await openNotes(); await visible(editorId);
  await sleep(1200); await key('up', { cmd: true });
  assert.equal((await h.stats()).renderer_backend, 'metal');
  const movie = await h.startWindowRecording(join(out, 'input-stability.mp4'), { fps: 60 });
  assert(movie.ok, JSON.stringify(movie)); recording = true;
  report.recording_start = movie;
  report.recording_start_ms = performance.now();
  await exercise('top-plain');
  await exercise('top-list', 'list');
  await exercise('top-code', 'code');
  await exercise('top-code-unwrapped', 'code', true);
  const editor = await visible(editorId);
  assert((await h.scrollAt(editor.rect.x + editor.rect.w / 2, editor.rect.y + editor.rect.h / 2, 0, -18000)).ok);
  await sleep(650);
  await exercise('middle-plain');
  await exercise('middle-list', 'list');
  await exercise('middle-code', 'code');
  await exercise('middle-code-unwrapped', 'code', true);
  report.recording = await h.stopWindowRecording(); recording = false;
  assert(report.recording.ok && report.recording.frame_count > 120, 'actual native window frames are recorded');
  await quit();
  report.status = issues.length ? 'failed' : 'passed';
  if (issues.length) process.exitCode = 1;
} catch (error) {
  report.status = 'failed'; report.error = String(error); report.phase = phase; process.exitCode = 1;
  if (app && app.exitCode === null) await h.screenshot(join(out, 'failure.png')).catch(() => {});
} finally {
  if (recording) report.recording = await h.stopWindowRecording().catch(error => ({ error: String(error) }));
  if (app && app.exitCode === null && app.signalCode === null) {
    await quit().catch(async () => { app?.kill('SIGTERM'); await Promise.race([appExit!.catch(() => {}), sleep(3000)]); });
    if (app && app.exitCode === null && app.signalCode === null) { app.kill('SIGKILL'); await appExit; }
  }
  report.issues = issues; report.issue_count = issues.length;
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  await writeFile(join(out, 'app.log'), log);
  await rm(root, { recursive: true, force: true });
  console.log(JSON.stringify({ status: report.status, phase: report.phase, error: report.error, samples: report.samples.length, issue_count: issues.length, first_issues: issues.slice(0, 8), evidence: out }));
}
