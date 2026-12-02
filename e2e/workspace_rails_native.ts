/** All top-level page rails share the host-sidebar column, using private fixtures.
 * node e2e/workspace_rails_native.ts <test-prefix> <evidence-directory>
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdir, mkdtemp, readFile, readdir, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.argv[2]);
const out = resolve(process.argv[3]);
await mkdir(out, { recursive: true });
const root = await realpath(await mkdtemp('/tmp/zw-workspace-rails-'));
const data = join(root, 'data'), rpc = join(root, 'rpc'), shell = join(root, 'shell');
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const shown = (n: any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? 1) > 0 && n.rect?.w > 0 && n.rect?.h > 0;
const visible = (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, 15000);
const exists = async (id: string) => (await h.query(id)).some(shown);
const click = async (id: string) => { report.action = id; const n = await visible(id); assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok); };
const key = async (name: string, mods: any = {}) => assert((await h.key(name, mods)).ok);
const rectClose = (actual: any, expected: any) => { for (const name of ['x', 'y', 'w', 'h']) assert(Math.abs(actual[name] - expected[name]) < 1, name + ': ' + JSON.stringify({ actual, expected })); };
const report: any = { status: 'running', prefix, scenes: [], checks: [] };
let app: ReturnType<typeof spawn> | undefined, exited: Promise<void> | undefined, log = '';
let width = 1440, height = 900;
async function scene(name: string, kind: 'host' | 'ai' | 'note') {
  const railId = kind === 'host' ? 'workspace.sidebar' : kind === 'ai' ? 'ai.workspace.left' : 'notes.navigation';
  const headerId = kind === 'host' ? 'sidebar.header' : kind === 'ai' ? 'ai.workspace.left.header' : 'notes.navigation.header';
  const collapseId = kind === 'host' ? 'sidebar.collapse' : kind === 'ai' ? 'ai.workspace.collapse' : 'notes.navigation.toggle';
  const expectedWidth = width < 1000 ? 220 : 238;
  const rail = await h.waitFor(async () => {
    const n = await visible(railId);
    return Math.abs(n.rect.y - 12) < 1 && Math.abs(n.rect.h - (height - 24)) < 1 && Math.abs(n.rect.w - expectedWidth) < 1 ? n : null;
  }, 10000);
  rectClose(rail.rect, { x: 12, y: 12, w: expectedWidth, h: height - 24 });
  const header = await visible(headerId);
  assert(Math.abs(header.rect.y - 67) < 1 && Math.abs(header.rect.h - 24) < 1, 'same header below native controls: ' + headerId);
  const collapse = await visible(collapseId);
  assert(Math.abs(collapse.rect.y + collapse.rect.h / 2 - 30) < 1, 'same native control row');
  assert(Math.abs(collapse.rect.x + collapse.rect.w / 2 - (12 + expectedWidth - 22)) < 1, 'same collapse-button right inset');
  const titlebar = await visible('workspace.titlebar');
  assert(Math.abs(titlebar.rect.x - (12 + expectedWidth + 24)) < 1, 'same content column');
  const tabs = await visible('workspace.tabs.capsule');
  assert(Math.abs(tabs.rect.x - titlebar.rect.x) < 1, 'visible rail owns native controls, tabs need no extra 96pt');
  if (kind === 'host') assert(!await exists('workspace.plugin.rail'));
  else { await visible('workspace.plugin.rail'); assert(!await exists('workspace.sidebar')); }
  await h.mouseMove(width - 8, height - 8);
  assert((await h.screenshot(join(out, name + '.png'))).ok);
  const snapshot = { name, kind, rail, header, collapse, titlebar, tabs };
  await writeFile(join(out, name + '.json'), JSON.stringify(snapshot, null, 2));
  report.scenes.push({ name, kind, rect: rail.rect, header: header.rect, collapse: collapse.rect, titlebar: titlebar.rect });
  return rail;
}
async function selectTab(index: number) { await key(String(index), { cmd: true }); }
async function newPage(id: string) { await click('toolbar.new_session'); await click(id); }
async function quit() {
  if (!app || app.exitCode !== null || app.signalCode !== null) return;
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  const deadline = Date.now() + 15000;
  while (app.exitCode === null && app.signalCode === null && Date.now() < deadline) {
    try { for (const id of ['local.close.accept', 'session.close.accept']) if (await exists(id)) await click(id); } catch {}
    await Promise.race([exited, h.sleep(75)]);
  }
  assert.equal(app.exitCode, 0); assert.equal(app.signalCode, null);
  app = undefined;
}
try {
  for (const dir of [data, rpc, shell, join(data, 'credentials')]) await mkdir(dir, { mode: 0o700 });
  await writeFile(join(data, 'credentials/.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[ui]\ntheme="light"\n[updates]\nauto_check=false\n[ai]\ndefault_provider="rail-fixture"\n[[ai.providers]]\nid="rail-fixture"\nkind="openai_compat"\nendpoint="http://127.0.0.1:65530/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="rail-fixture"\ncontext_window=32768\ndefault=true\n');
  await writeFile(join(data, 'hosts.toml'), '[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="ssh"\nauth_mode="password"\nname="侧栏验收"\nhost="127.0.0.1"\nport=65530\nuser="fixture"\n');
  await writeFile(join(shell, '.zshrc'), "PS1='workspace-rails%# '\n");
  const home = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())'], { encoding: 'utf8', env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root } }).trim();
  assert.equal(await realpath(home), root);
  const lib = '11111111111111111111111111111111', note = '22222222222222222222222222222222';
  const documents = join(data, 'notes/libraries', lib, 'documents'); await mkdir(documents, { recursive: true });
  await writeFile(join(documents, '../library.json'), JSON.stringify({ id: lib, name: '项目' }));
  await writeFile(join(documents, note + '.json'), JSON.stringify({ id: note, library_id: lib, folder_id: null, title: '笔记侧栏验收', body_md: '# 章节\n\n保留输入和文档。\n', updated_at: 1796202044000 }));
  await writeFile(join(data, 'notes/libraries/last-document.json'), JSON.stringify({ library_id: lib, note_id: note }));
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  app = spawn(join(prefix, 'bin/zerowork'), [], { cwd: root, env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0', ZDOTDIR: shell, ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '' }, stdio: ['ignore', 'ignore', 'pipe'] });
  app.stderr?.on('data', chunk => { log += String(chunk); });
  exited = new Promise<void>((ok, fail) => { app!.once('close', () => ok()); app!.once('error', fail); });
  void exited.catch(() => {});
  await h.waitForServerReady(30000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
  const scopes = await readdir(join(root, 'Library/Application Support/com.zerowork.updater'));
  assert.equal(scopes.length, 1);
  await assert.rejects(readFile(join(root, 'Library/Application Support/com.zerowork.updater', scopes[0], 'check.json')), { code: 'ENOENT' });
  assert((await h.resizeWindow(width, height)).ok);
  await newPage('session.menu.local'); await visible('terminal.surface');
  const host = await scene('01-host', 'host');
  await newPage('session.menu.ai'); await visible('ai.workspace.shell');
  const aiRail = await scene('02-ai', 'ai');
  await visible('ai.workspace.session.0');
  assert(!await exists('ai.workspace.search.input'), 'search starts within the title row as a compact action');
  const history = await visible('ai.workspace.history');
  assert(history.rect.y > 800, 'history remains reachable in the footer without occupying header actions');
  await click('ai.workspace.search.toggle');
  const searchWell = await h.waitFor(async () => {
    const node = await visible('ai.workspace.search.well');
    return node.rect.w > 150 ? node : null;
  }, 5000);
  assert(Math.abs(searchWell.rect.y + searchWell.rect.h / 2 - 79) < 1, 'expanded search keeps the host header baseline');
  assert((await h.type_('不存在的会话-搜索验收')).ok);
  await visible('ai.workspace.sessions.empty');
  assert(!await exists('ai.workspace.session.0'), 'inline search filters actual conversation rows');
  assert.equal((await h.inputState('ai.workspace.search.input')).buffer, '不存在的会话-搜索验收');
  await scene('02a-ai-search-filter', 'ai');
  await click('ai.workspace.search.clear');
  await visible('ai.workspace.session.0');
  assert.equal((await h.inputState('ai.workspace.search.input')).buffer, '');
  assert((await h.type_('新对话')).ok);
  await visible('ai.workspace.session.0');
  await click('ai.workspace.search.toggle');
  await h.waitFor(async () => !await exists('ai.workspace.search.input') && await exists('ai.workspace.left.title') || null, 5000);
  assert.equal((await h.inputState('ai.workspace.search.input')).buffer, '', 'closing search also clears its filter');
  assert.equal((await scene('02b-ai-search-closed', 'ai')).id, aiRail.id);
  await click('ai.prompt'); assert((await h.type_('侧栏创建动作保留旧会话草稿')).ok);
  assert.equal((await h.inputState('ai.prompt')).buffer, '侧栏创建动作保留旧会话草稿');
  await click('ai.workspace.new');
  await visible('ai.session.close.confirmation');
  await click('ai.session.close.accept');
  await h.waitFor(async () => (await h.inputState('ai.prompt')).buffer === '' || null, 10000);
  assert.equal((await scene('02c-ai-created', 'ai')).id, aiRail.id, 'create retains the navigation rail');
  await click('ai.workspace.collapse');
  await h.waitFor(async () => !await exists('workspace.plugin.rail') || null, 6000);
  assert((await visible('workspace.tabs.capsule')).rect.x >= 108, 'collapsed rail reserves native controls');
  await click('ai.workspace.expand');
  assert.equal((await scene('03-ai-restored', 'ai')).id, aiRail.id);
  await key('b', { cmd: true });
  await h.waitFor(async () => !await exists('workspace.plugin.rail') || null, 6000);
  await key('b', { cmd: true });
  assert.equal((await scene('03-ai-keyboard-restored', 'ai')).id, aiRail.id);
  await newPage('session.menu.notes'); await visible('notes.editor.active');
  const noteRail = await scene('04-note', 'note');
  const editor = await visible('notes.editor.active');
  await click('notes.navigation.toggle');
  await h.waitFor(async () => !await exists('workspace.plugin.rail') || null, 6000);
  await key('b', { cmd: true, alt: true });
  assert.equal((await scene('05-note-restored', 'note')).id, noteRail.id);
  assert.equal((await visible('notes.editor.active')).id, editor.id);
  for (const [index, kind] of [[1, 'host'], [2, 'ai'], [3, 'note']] as const) { await selectTab(index); await scene('06-switch-' + kind, kind); }
  width = 860; height = 630; assert((await h.resizeWindow(width, height)).ok);
  for (const [index, kind] of [[1, 'host'], [2, 'ai'], [3, 'note']] as const) { await selectTab(index); await scene('07-narrow-' + kind, kind); }
  width = 1440; height = 900; assert((await h.resizeWindow(width, height)).ok);
  await selectTab(1); assert.equal((await scene('08-host-return', 'host')).id, host.id);
  await key('n', { cmd: true, alt: true });
  const floating = await visible('notes.floating');
  rectClose(floating.rect, { x: 468, y: 60, w: 960, h: 828 });
  assert.equal((await visible('notes.editor.active')).id, editor.id);
  assert(!await exists('workspace.plugin.rail'));
  await scene('09-host-with-float', 'host');
  await click('notes.floating.close');
  await selectTab(2); await visible('ai.workspace.left'); await key('w', { cmd: true });
  await visible('notes.workspace'); await scene('10-ai-closed', 'note');
  await key('w', { cmd: true }); await visible('terminal.surface'); await scene('11-note-closed', 'host');
  report.checks.push('Host, AI and Note rails use the same x/y/width/height and title/control baselines.', 'AI inline header search expands, filters, clears and closes in the same row; creation opens a fresh draft, and history remains reachable in the footer.', 'Tab switching, collapse/restore and narrow resize preserve original nodes and editor.', 'Floating Note retains its 960×828 geometry while the host sidebar remains active.');
  await quit(); report.status = 'passed';
} catch (error) {
  report.status = 'failed'; report.error = String(error);
  if (app?.exitCode === null) await h.screenshot(join(out, 'failure.png')).catch(() => {});
  throw error;
} finally {
  try { await quit(); } catch (error) { report.cleanup = String(error); }
  if (app?.exitCode === null && app.signalCode === null) { app.kill('SIGTERM'); await Promise.race([exited, h.sleep(5000)]); }
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  await writeFile(join(out, 'app.log'), log);
  if (!app || app.exitCode !== null || app.signalCode !== null) await rm(root, { recursive: true, force: true });
}
console.log(JSON.stringify({ status: report.status, scenes: report.scenes.length, out }));
