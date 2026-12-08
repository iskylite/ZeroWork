/** Native Note workspace gate/layout/restore acceptance. Uses only owned fixture data.
 * ZW_NOTES_TEST_PREFIX=/tmp/prefix node e2e/notes_workspace_native.ts /tmp/evidence
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { mkdir, mkdtemp, readFile, readdir, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.env.ZW_NOTES_TEST_PREFIX ?? 'zig-out');
const out = resolve(process.argv[2] ?? '/tmp/zw-notes-workspace-evidence');
const root = await realpath(await mkdtemp('/tmp/zw-notes-workspace-'));
const data = join(root, 'data'), shell = join(root, 'shell');
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const report: any = { root, prefix, status: 'running', checks: [], geometry: {} };
const shown = (n: any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? n.opacity ?? 1) > 0 && n.rect?.w > 0 && n.rect?.h > 0;
const flatten = (v: any): any[] => Array.isArray(v) ? v.flatMap(flatten) : v && typeof v === 'object' ? [v, ...flatten(v.children ?? [])] : [];
const text = (n: any) => flatten(n).map(n => n.text ?? '').join('');
const visible = (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, 12000);
const exists = async (id: string) => (await h.query(id)).some(shown);
const click = async (id: string) => {
  report.phase = 'click ' + id;
  const n = await visible(id);
  assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok);
};
const press = async (key: string, mods: any = {}) => assert((await h.key(key, mods)).ok);
let app: ChildProcess | undefined, ended: Promise<void> | undefined;
let log = '';
async function launch(label: string) {
  const rpc = join(root, 'rpc-' + label);
  await mkdir(rpc);
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  log = '';
  app = spawn(join(prefix, 'bin/zerowork'), [], {
    cwd: root,
    env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root,
      ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0', ZDOTDIR: shell,
      ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1',
      ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '' },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  app.stderr?.on('data', chunk => { log += String(chunk); });
  ended = new Promise<void>((ok, fail) => { app!.once('close', () => ok()); app!.once('error', fail); });
  void ended.catch(() => {});
  await h.waitForServerReady(30000);
  const owner = JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8'));
  assert.equal(Number(owner.pid), app.pid);
  assert((await h.resizeWindow(1440, 900)).ok);
  const scopes = await readdir(join(root, 'Library/Application Support/com.zerowork.updater'));
  assert.equal(scopes.length, 1, 'updater must use only fixture home');
  await assert.rejects(readFile(join(root, 'Library/Application Support/com.zerowork.updater', scopes[0], 'check.json')), { code: 'ENOENT' });
}
async function quit() {
  if (!app || app.exitCode !== null || app.signalCode !== null) return;
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  const until = Date.now() + 15000;
  while (app.exitCode === null && app.signalCode === null && Date.now() < until) {
    try { for (const id of ['local.close.accept', 'session.close.accept']) if (await exists(id)) await click(id); } catch {}
    await Promise.race([ended, h.sleep(100)]);
  }
  assert.equal(app.exitCode, 0, 'fixture exits normally');
  assert.equal(app.signalCode, null);
  await writeFile(join(out, 'app-' + report.launch + '.log'), log);
  app = undefined;
}
async function openNotes() {
  await click('toolbar.new_session'); await click('session.menu.notes'); await visible('notes.workspace');
}
async function mainGeometry(label: string) {
  const workspace = await visible('notes.workspace'), nav = await visible('notes.navigation'), scroll = await visible('notes.document.scroll');
  const titlebar = await visible('workspace.titlebar'), tabs = await visible('workspace.tabs.capsule');
  // Both rail and content start below the fixed title bar, on the same line.
  assert(Math.abs(nav.rect.x - titlebar.rect.x) < 1, 'Note rail shares the host rail column');
  assert(nav.rect.y > titlebar.rect.y + titlebar.rect.h, 'rail starts below the fixed title bar');
  assert(Math.abs(nav.rect.y - workspace.rect.y) < 1, 'rail and content share the same top edge');
  assert(Math.abs(nav.rect.y + nav.rect.h - workspace.rect.y - workspace.rect.h) < 1, 'rail and content share bottom edge');
  // Both cards sit in the same row, so their gutter is the shell's body gap.
  assert(Math.abs(workspace.rect.x - nav.rect.x - nav.rect.w - 12) < 1, 'content uses the shell body gutter: ' + JSON.stringify({ nav: nav.rect, workspace: workspace.rect }));
  assert(Math.abs(titlebar.rect.x - nav.rect.x) < 1, 'title bar spans the whole window row');
  const capsule = await visible('sidebar.collapse.capsule');
  const toggle = await visible('sidebar.collapse'), titleGap = nav.rect.y - titlebar.rect.y - titlebar.rect.h;
  assert(Math.abs(capsule.rect.x - titlebar.rect.x - 79) < 1 && Math.abs(capsule.rect.w - 36) < 1 && Math.abs(capsule.rect.h - titlebar.rect.h) < 1 && Math.abs(tabs.rect.x - capsule.rect.x - capsule.rect.w - titleGap) < 1, 'Note rail leaves the independent toggle island next to the tab capsule');
  assert(Math.abs(toggle.rect.w - 28) < 1 && Math.abs(toggle.rect.h - 28) < 1 && Math.abs(toggle.rect.x - (capsule.rect.x + 4)) < 1 && Math.abs(toggle.rect.y - (capsule.rect.y + 4)) < 1, 'Note rail toggle button stays centered inside its 36x36 island');
  assert(Math.abs(tabs.rect.y - titlebar.rect.y) < 1, 'tabs stay on the fixed title bar row');
  const labelNode = flatten(nav).find(n => n.text === '笔记库');
  // The rail header sits its own inner padding below the card top; it no longer
  // reserves a traffic-light safe area inside the card.
  assert(labelNode && Math.abs(labelNode.rect.y + labelNode.rect.h / 2 - (nav.rect.y + 23)) < 1, 'library title sits its own header row below the card top');
  assert(!await exists('workspace.sidebar'), 'host rail hidden in Note tab');
  assert(!await exists('workspace.sidebar.restore'), 'host restore control hidden in Note tab');
  assert(Math.abs(nav.rect.w - 238) < 2, 'same default left rail width as host pages');
  assert(Math.abs(scroll.rect.x - workspace.rect.x) < 1, 'document fills the independent content column');
  // The document toolbar owns its own measured row; the scroll area starts
  // exactly below it instead of reserving a hard-coded header height.
  const toolbar = await visible('notes.document.toolbar');
  assert(Math.abs(scroll.rect.y - (workspace.rect.y + toolbar.rect.h)) < 1, 'document scroll starts below the toolbar row');
  const breadcrumb = await visible('notes.breadcrumb.library');
  assert(Math.abs(breadcrumb.rect.y + breadcrumb.rect.h / 2 - (toolbar.rect.y + toolbar.rect.h / 2)) < 1, 'breadcrumb shares the toolbar vertical center');
  if (await exists('notes.title')) {
    // The reading column is a centered 820pt measure inside the content card,
    // so its left edge is independent of the toolbar's own inner padding.
    const title = await visible('notes.title');
    assert(Math.abs(title.rect.w - 820) < 2, 'document uses the readable measure');
    assert(Math.abs(title.rect.x + title.rect.w / 2 - (workspace.rect.x + workspace.rect.w / 2)) < 2, 'document measure stays centered in the content column');
  }
  assert(scroll.rect.x + scroll.rect.w <= workspace.rect.x + workspace.rect.w + 2);
  report.geometry[label] = { workspace: workspace.rect, tree: nav.rect, document: scroll.rect, breadcrumb: breadcrumb.rect };
  await writeFile(join(out, label + '.json'), JSON.stringify({ workspace, nav, scroll, titlebar, tabs, breadcrumb }, null, 2));
  assert((await h.screenshot(join(out, label + '.png'))).ok);
}
const libraries = join(data, 'notes/libraries');
const daily = '11111111111111111111111111111111', project = '22222222222222222222222222222222';
const older = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', recent = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const body = '# 1. CPU相关测试\n\nCPU STREAM 性能全部正常\n\n# 2. DCU测试\n\n## 2.1. 问题节点\n\ncomput045 DCU丢卡\n\n```shell\nlspci | grep -i display\nrocm-smi\n```\n\n## 2.2. DCU STREAM\n\n同时存在64GB和32GB卡\n';
async function seed() {
  for (const [id, name] of [[daily, '日常'], [project, '项目']]) {
    await mkdir(join(libraries, id, 'documents'), { recursive: true });
    await writeFile(join(libraries, id, 'library.json'), JSON.stringify({ id, name, folders: [] }));
  }
  for (const [library_id, id, title, body_md, updated_at] of [
    [daily, older, '随笔-RSI-论文', '日常记录', 1796181999000],
    [project, recent, '山东历城项目', body, 1796202044000],
  ] as const) await writeFile(join(libraries, library_id, 'documents', id + '.json'), JSON.stringify({
    id, library_id, folder_id: null, title, body_md, updated_at, created_at: 1796181999000,
  }));
}
async function title(name: string) {
  return h.waitFor(async () => (await h.query('notes.title')).find(n => shown(n) && text(n).includes(name)) ?? null, 12000);
}
try {
  await mkdir(out, { recursive: true });
  await mkdir(data, { mode: 0o700 }); await mkdir(shell, { mode: 0o700 }); await mkdir(join(data, 'credentials'), { mode: 0o700 });
  await writeFile(join(data, 'credentials/.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[ui]\ntheme="light"\n[updates]\nauto_check=false\n');
  await writeFile(join(shell, '.zshrc'), "PS1='notes-workspace%# '\n");
  const home = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())'],
    { encoding: 'utf8', env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root } }).trim();
  assert.equal(await realpath(home), root);
  report.launch = 'empty'; await launch('empty'); await openNotes();
  assert(!await exists('notes.document.empty'), 'no folder creation CTA in empty document');
  assert(!await exists('notes.title'), 'empty workspace has no synthetic document');
  await mainGeometry('01-empty');
  const emptyDirs = (await readdir(libraries, { withFileTypes: true })).filter(e => e.isDirectory());
  assert.equal(emptyDirs.length, 0, 'opening empty Note does not create a library');
  report.checks.push('empty main workspace contains left Note tree and blank body, no automatic library');
  await quit(); await seed();

  report.launch = 'fallback'; await launch('fallback'); await openNotes(); await title('山东历城项目');
  const shownEditor = await visible('notes.editor.active');
  const paragraph = flatten(shownEditor).find(n => n.text?.includes('CPU STREAM'));
  assert(paragraph);
  assert((await h.clickAt(paragraph.rect.x + 120, paragraph.rect.y + paragraph.rect.h / 2)).ok);
  await mainGeometry('02-document');
  const editor = await visible('notes.editor.active');
  assert.equal((await h.inputState('notes.editor.active')).buffer, body);
  report.checks.push('missing last-document pointer selects most recently updated valid document');
  // The single title-bar control toggles whichever rail owns the column, so
  // the notes rail no longer carries a duplicate inside its own card.
  await click('sidebar.collapse');
  await h.waitFor(async () => !await exists('notes.navigation') || null, 5000);
  assert(!await exists('workspace.sidebar'));
  await press('b', { cmd: true, alt: true }); await visible('notes.navigation');
  assert.equal((await visible('notes.editor.active')).id, editor.id, 'tree toggle retains editor');
  report.checks.push('left tree toggle preserves native editor');

  const beforeZoom = (await visible('notes.workspace')).rect;
  assert((await h.clickAt(800, 30, 2)).ok);
  await h.waitFor(async () => {
    const next = (await visible('notes.workspace')).rect;
    return Math.abs(next.w - beforeZoom.w) > 10 || Math.abs(next.h - beforeZoom.h) > 10 ? next : null;
  }, 8000);
  await mainGeometry('03-maximized');
  assert((await h.clickAt(800, 30, 2)).ok);
  report.checks.push('native maximize and restore keep Note title below titlebar and tabs clear of traffic lights');
  assert((await h.resizeWindow(860, 630)).ok);
  await h.waitFor(async () => (await visible('notes.workspace')).rect.w < 900 || null);
  if (!await exists('notes.navigation')) await press('b', { cmd: true, alt: true });
  const tight = await visible('notes.workspace'), tightNav = await visible('notes.navigation');
  const tightBar = await visible('workspace.titlebar');
  assert(Math.abs(tightNav.rect.x - tightBar.rect.x) < 1 && tightNav.rect.y > tightBar.rect.y + tightBar.rect.h, 'minimum-size window keeps the rail on the fixed bar line');
  assert(Math.abs(tight.rect.y - tightNav.rect.y) < 1, 'narrow rail and content share the same top edge');
  assert(Math.abs(tight.rect.x - tightNav.rect.x - tightNav.rect.w - 12) < 1, 'narrow content follows the shell gutter');
  const tightDocument = await visible('notes.document.scroll');
  assert(tightDocument.rect.w > 360, 'minimum-size window retains a usable editor');
  report.geometry.compact = { workspace: tight.rect, tree: tightNav.rect };
  assert((await h.screenshot(join(out, '03-compact.png'))).ok);
  if (await exists('notes.navigation.dismiss')) await click('notes.navigation.dismiss');
  assert((await h.resizeWindow(1440, 900)).ok);
  await h.waitFor(async () => (await visible('notes.workspace')).rect.w > 1000 || null);

  await click('toolbar.new_session'); await click('session.menu.local'); await visible('terminal.surface');
  await visible('workspace.sidebar');
  await press('n', { cmd: true, alt: true }); const floating = await visible('notes.floating');
  await title('山东历城项目');
  assert(!await exists('notes.document.empty'));
  assert.equal((await visible('notes.editor.active')).id, editor.id, 'tab and float share native editor');
  assert(Math.abs(floating.rect.w - 960) < 2, 'float keeps prior width');
  await visible('workspace.sidebar');
  report.geometry.floating = floating.rect;
  const referenceTool = await visible('notes.document.copy-reference');
  assert(referenceTool.rect.x > floating.rect.x + floating.rect.w / 2);
  assert((await h.mouseMove(referenceTool.rect.x + referenceTool.rect.w / 2, referenceTool.rect.y + referenceTool.rect.h / 2)).ok);
  await h.sleep(750);
  assert((await h.screenshot(join(out, '04-reference-tooltip.png'))).ok);
  // Exercise the real button, but do not replace a user's non-text pasteboard.
  if (process.env.ZW_RUN_CLIPBOARD_ASSERT === '1') {
    const priorPasteboard = execFileSync('/usr/bin/pbpaste');
    try {
      await click('notes.document.copy-reference');
      const copied = execFileSync('/usr/bin/pbpaste', { encoding: 'utf8' });
      assert.match(copied, /^\[山东历城项目\]\(zerowork:\/\/note\/[0-9a-f]{32}\/[0-9a-f]{32}\)$/);
    } finally {
      execFileSync('/usr/bin/pbcopy', { input: priorPasteboard });
    }
  }
  report.checks.push('active note exposes the direct copy-reference button beside the floating toolbar');

  assert((await h.screenshot(join(out, '04-floating.png'))).ok);
  report.checks.push('connection restores host rail; float retains prior geometry, document, and editor identity');
  await click('notes.floating.close'); await quit();

  // Explicit old selection must win over the recent-note fallback at restart.
  await writeFile(join(libraries, 'last-document.json'), JSON.stringify({ library_id: daily, note_id: older }));
  report.launch = 'last'; await launch('last'); await openNotes(); await title('随笔-RSI-论文');
  assert.equal((await h.inputState('notes.editor.active')).buffer, '日常记录');
  report.checks.push('fresh process restores explicit last document rather than most recent timestamp');
  await quit();
  report.status = 'passed';
} catch (error) {
  report.status = 'failed'; report.error = String(error); report.log = log;
  if (app?.exitCode === null && app.signalCode === null) {
    report.nodes = {};
    for (const id of ['notes.workspace', 'notes.navigation', 'notes.title', 'notes.document.empty', 'workspace.sidebar']) report.nodes[id] = await h.query(id).catch(() => []);
    await h.screenshot(join(out, 'failure.png')).catch(() => {});
  }
  throw error;
} finally {
  try { await quit(); } catch (error) { report.cleanup = String(error); }
  if (app?.exitCode === null && app.signalCode === null) { app.kill('SIGTERM'); await Promise.race([ended, h.sleep(5000)]); }
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  if (!app || app.exitCode !== null || app.signalCode !== null) await rm(root, { recursive: true, force: true });
}
console.log(JSON.stringify({ status: report.status, checks: report.checks, out }));
