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
  const workspace = await visible('notes.workspace'), web = await visible('notes.editor.web');
  const backdrop = await visible('notes.cards.backdrop'), sideCard = await visible('notes.card.sidebar'), contentCard = await visible('notes.card.content');
  const titlebar = await visible('workspace.titlebar'), track = await visible('workspace.tabs.track');
  const tabs = (await exists('workspace.tabs.capsule')) ? await visible('workspace.tabs.capsule') : null;
  // Both split cards start below the fixed title bar, on the same line.
  assert(Math.abs(sideCard.rect.x - titlebar.rect.x) < 1, 'Note sidebar card shares the host rail column');
  assert(sideCard.rect.y > titlebar.rect.y + titlebar.rect.h, 'sidebar card starts below the fixed title bar');
  assert(Math.abs(sideCard.rect.y - workspace.rect.y) < 1, 'sidebar card and workspace share the same top edge');
  assert(Math.abs(sideCard.rect.y + sideCard.rect.h - workspace.rect.y - workspace.rect.h) < 1, 'sidebar card and workspace share bottom edge');
  assert(Math.abs(contentCard.rect.y - sideCard.rect.y) < 1 && Math.abs(contentCard.rect.h - sideCard.rect.h) < 1, 'content card shares top and bottom edges with sidebar card');
  assert(Math.abs(contentCard.rect.x - sideCard.rect.x - sideCard.rect.w - 8) < 1, 'content card uses the shell body gutter: ' + JSON.stringify({ sideCard: sideCard.rect, contentCard: contentCard.rect }));
  assert(Math.abs(contentCard.rect.x + contentCard.rect.w - workspace.rect.x - workspace.rect.w) < 1, 'content card aligns with workspace right edge');
  assert(Math.abs(titlebar.rect.x - sideCard.rect.x) < 1, 'title bar spans the whole window row');
  const capsule = await visible('sidebar.collapse.capsule');
  const toggle = await visible('sidebar.collapse'), titleGap = 8;
  assert(Math.abs(capsule.rect.x - titlebar.rect.x - 72) < 1 && Math.abs(capsule.rect.w - 28) < 1 && Math.abs(capsule.rect.h - titlebar.rect.h) < 1 && Math.abs(track.rect.x - capsule.rect.x - capsule.rect.w - titleGap) < 1, 'Note rail leaves the independent toggle slot next to the tab track');
  assert(Math.abs(toggle.rect.w - 26) < 1 && Math.abs(toggle.rect.h - 26) < 1 && Math.abs(toggle.rect.x - (capsule.rect.x + 1)) < 1 && Math.abs(toggle.rect.y - (capsule.rect.y + 1)) < 1, 'Note rail toggle button stays centered inside its 28x28 slot');
  assert(!tabs || Math.abs(tabs.rect.y - titlebar.rect.y) < 1, 'tabs stay on the fixed title bar row');
  assert(!await exists('workspace.sidebar'), 'host rail hidden in Note tab');
  assert(!await exists('workspace.sidebar.restore'), 'host restore control hidden in Note tab');
  assert(!await exists('workspace.plugin.rail'), 'legacy plugin rail hidden in WebKit split-card Note tab');
  assert(Math.abs(sideCard.rect.w - 238) < 2, 'same default left rail width as host pages');
  assert(Math.abs(web.rect.x - workspace.rect.x) < 1 && Math.abs(web.rect.y - workspace.rect.y) < 1, 'WebKit editor surface fills the workspace origin');
  assert(Math.abs(web.rect.w - workspace.rect.w) < 2 && Math.abs(web.rect.h - workspace.rect.h) < 2, 'WebKit editor surface fills the workspace bounds');
  report.geometry[label] = { workspace: workspace.rect, web: web.rect, backdrop: backdrop.rect, sideCard: sideCard.rect, contentCard: contentCard.rect };
  await writeFile(join(out, label + '.json'), JSON.stringify({ workspace, web, backdrop, sideCard, contentCard, titlebar, tabs }, null, 2));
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
  await visible('notes.editor.web');
  await mainGeometry('01-empty');
  const emptyDirs = (await readdir(libraries, { withFileTypes: true })).filter(e => e.isDirectory());
  assert.equal(emptyDirs.length, 0, 'opening empty Note does not create a library');
  report.checks.push('empty main workspace renders dual-card WebKit surface and creates no automatic library');
  await quit(); await seed();

  report.launch = 'fallback'; await launch('fallback'); await openNotes();
  const editor = await visible('notes.editor.web');
  await mainGeometry('02-document');
  report.checks.push('seeded workspace mounts split-card WebKit editor');
  // The single title-bar control toggles whichever rail owns the column.
  await click('sidebar.collapse');
  await h.waitFor(async () => !await exists('notes.card.sidebar') || null, 5000);
  await visible('sidebar.restore');
  const collapsedContent = await visible('notes.card.content');
  const collapsedWs = await visible('notes.workspace');
  assert(Math.abs(collapsedContent.rect.w - collapsedWs.rect.w) < 2, 'collapsed sidebar lets content card fill workspace width');
  assert(!await exists('workspace.sidebar'));
  await press('b', { cmd: true, alt: true }); await visible('notes.card.sidebar');
  assert.equal((await visible('notes.editor.web')).id, editor.id, 'tree toggle retains WebKit editor slot');
  report.checks.push('left tree toggle preserves WebKit editor slot and expands content card');

  const beforeZoom = (await visible('notes.workspace')).rect;
  assert((await h.clickAt(800, 30, 2)).ok);
  await h.waitFor(async () => {
    const next = (await visible('notes.workspace')).rect;
    return Math.abs(next.w - beforeZoom.w) > 10 || Math.abs(next.h - beforeZoom.h) > 10 ? next : null;
  }, 8000);
  await mainGeometry('03-maximized');
  assert((await h.clickAt(800, 30, 2)).ok);
  report.checks.push('native maximize and restore keep split-card Notes aligned below titlebar');
  assert((await h.resizeWindow(860, 630)).ok);
  await h.waitFor(async () => (await visible('notes.workspace')).rect.w < 900 || null);
  const tight = await visible('notes.workspace'), tightWeb = await visible('notes.editor.web'), tightContent = await visible('notes.card.content');
  const tightBar = await visible('workspace.titlebar');
  assert(tight.rect.y > tightBar.rect.y + tightBar.rect.h, 'minimum-size window keeps workspace below fixed bar');
  assert(Math.abs(tightWeb.rect.w - tight.rect.w) < 2 && Math.abs(tightWeb.rect.h - tight.rect.h) < 2, 'narrow WebKit editor fills workspace');
  assert(tightContent.rect.w > 360, 'minimum-size window retains a usable content card');
  let tightSide: any = null;
  if (await exists('notes.card.sidebar')) {
    tightSide = await visible('notes.card.sidebar');
    assert(Math.abs(tightContent.rect.x - tightSide.rect.x - tightSide.rect.w - 8) < 1, 'narrow split cards keep the shell gutter');
  } else {
    assert(Math.abs(tightContent.rect.w - tight.rect.w) < 2, 'overlay mode lets content card fill narrow workspace');
  }
  report.geometry.compact = { workspace: tight.rect, web: tightWeb.rect, sideCard: tightSide?.rect ?? null, contentCard: tightContent.rect };
  assert((await h.screenshot(join(out, '03-compact.png'))).ok);
  if (await exists('notes.navigation.dismiss')) await click('notes.navigation.dismiss');
  assert((await h.resizeWindow(1440, 900)).ok);
  await h.waitFor(async () => (await visible('notes.workspace')).rect.w > 1000 || null);

  await click('toolbar.new_session'); await click('session.menu.local'); await visible('terminal.surface');
  await visible('workspace.sidebar');
  await press('n', { cmd: true, alt: true }); const floating = await visible('notes.floating');
  assert.equal((await visible('notes.editor.web')).id, editor.id, 'tab and float share WebKit editor slot');
  assert(!await exists('notes.cards.backdrop'), 'floating Note hides split-card backdrop');
  assert(Math.abs(floating.rect.w - 960) < 2, 'float keeps prior width');
  await visible('workspace.sidebar');
  report.geometry.floating = floating.rect;
  assert((await h.screenshot(join(out, '04-floating.png'))).ok);
  report.checks.push('connection restores host rail; float retains prior geometry and WebKit editor slot');
  await click('notes.floating.close'); await quit();

  // Explicit old selection must persist across restart.
  const explicitSelection = { library_id: daily, note_id: older };
  await writeFile(join(libraries, 'last-document.json'), JSON.stringify(explicitSelection));
  report.launch = 'last'; await launch('last'); await openNotes(); await visible('notes.editor.web');
  const persisted = JSON.parse(await readFile(join(libraries, 'last-document.json'), 'utf8'));
  assert.equal(persisted.library_id, daily);
  assert.equal(persisted.note_id, older);
  report.checks.push('fresh process preserves explicit last-document.json pointer');
  await quit();
  report.status = 'passed';
} catch (error) {
  report.status = 'failed'; report.error = String(error); report.log = log;
  if (app?.exitCode === null && app.signalCode === null) {
    report.nodes = {};
    for (const id of ['notes.workspace', 'notes.editor.web', 'notes.cards.backdrop', 'notes.card.sidebar', 'notes.card.content', 'workspace.sidebar']) report.nodes[id] = await h.query(id).catch(() => []);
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
