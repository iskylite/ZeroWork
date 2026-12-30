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
async function scene(name: string, kind: 'host' | 'note') {
  // The title bar is one fixed window row: every column below it - both rails
  // and the content card - starts on the same line and ends on the same bottom.
  const bar = await visible('workspace.titlebar');
  const outer = bar.rect.x;
  const barHeight = bar.rect.h;
  const expectedWidth = width < 1000 ? 220 : 238;
  const content = await visible('workspace.pane');
  const bodyTop = content.rect.y;
  assert(bodyTop > bar.rect.y + barHeight, 'columns start below the fixed title bar');
  let rail: any = null;
  let header: any = null;
  if (kind === 'host') {
    rail = await h.waitFor(async () => {
      const n = await visible('workspace.sidebar');
      return Math.abs(n.rect.y - bodyTop) < 1 && Math.abs(n.rect.h - (height - outer - bodyTop)) < 1 && Math.abs(n.rect.w - expectedWidth) < 1 ? n : null;
    }, 10000);
    rectClose(rail.rect, { x: outer, y: bodyTop, w: expectedWidth, h: height - outer - bodyTop });
    assert(Math.abs(content.rect.y - rail.rect.y) < 1, 'rail card top matches the content card top');
    assert(Math.abs(content.rect.y + content.rect.h - (rail.rect.y + rail.rect.h)) < 1, 'rail card bottom matches the content card bottom');
    header = await visible('sidebar.header');
    assert(Math.abs(header.rect.y - (rail.rect.y + 9)) < 1 && Math.abs(header.rect.h - 28) < 1, 'rail header sits its own inner padding below the card top: ' + JSON.stringify(header.rect));
  } else {
    await visible('notes.workspace');
    await visible('notes.editor.web');
    await visible('notes.cards.backdrop');
    const contentCard = await visible('notes.card.content');
    assert(!await exists('workspace.sidebar'), 'host rail hidden in Note tab');
    assert(!await exists('workspace.plugin.rail'), 'legacy plugin rail hidden in WebKit split-card Note tab');
    if (width >= 1000 || await exists('notes.card.sidebar')) {
      rail = await h.waitFor(async () => {
        const n = await visible('notes.card.sidebar');
        return Math.abs(n.rect.y - bodyTop) < 1 && Math.abs(n.rect.h - (height - outer - bodyTop)) < 1 && Math.abs(n.rect.w - expectedWidth) < 1 ? n : null;
      }, 10000);
      rectClose(rail.rect, { x: outer, y: bodyTop, w: expectedWidth, h: height - outer - bodyTop });
      assert(Math.abs(contentCard.rect.x - rail.rect.x - rail.rect.w - 8) < 1, 'content card uses the shell gutter');
      assert(Math.abs(contentCard.rect.y - rail.rect.y) < 1 && Math.abs(contentCard.rect.h - rail.rect.h) < 1, 'content card shares top and bottom edges with sidebar card');
    } else {
      rectClose(contentCard.rect, content.rect);
    }
  }
  const capsule = await visible('sidebar.collapse.capsule');
  assert(Math.abs(capsule.rect.x - (outer + 72)) < 1 && Math.abs(capsule.rect.y - outer) < 1 && Math.abs(capsule.rect.w - 28) < 1 && Math.abs(capsule.rect.h - barHeight) < 1, 'rail toggle matches top-bar height and follows native controls');
  const collapseId = rail ? 'sidebar.collapse' : 'sidebar.restore';
  const collapse = await visible(collapseId);
  assert(Math.abs(collapse.rect.w - 26) < 1 && Math.abs(collapse.rect.h - 26) < 1, 'rail toggle button matches 26x26 top-bar button size');
  assert(Math.abs(collapse.rect.x - (capsule.rect.x + 1)) < 1 && Math.abs(collapse.rect.y - (capsule.rect.y + 1)) < 1, 'rail toggle button stays centered inside its slot');
  assert(!await exists('notes.navigation.toggle'), 'a hosted plugin rail keeps no duplicate toggle in its card');
  const titlebar = await visible('workspace.titlebar');
  assert(Math.abs(titlebar.rect.x - outer) < 1, 'title bar spans the whole window row');
  assert(Math.abs(titlebar.rect.y - outer) < 1, 'title bar is the top-most row');
  const track = await visible('workspace.tabs.track');
  const titleGap = 8;
  assert(Math.abs(track.rect.x - (capsule.rect.x + capsule.rect.w) - titleGap) < 1, 'tab track immediately follows the toggle slot regardless of rail width');
  const tabsShown = await exists('workspace.tabs.capsule');
  const tabs = tabsShown ? await visible('workspace.tabs.capsule') : null;
  if (tabs) {
    assert(Math.abs(tabs.rect.x - track.rect.x) < 1 && tabs.rect.w <= track.rect.w + 1, 'tab trough hugs tabs inside the track');
    assert(Math.abs(tabs.rect.y - outer) < 1, 'tabs stay on the title bar row');
  }
  const tools = (await h.query('toolbar.compact')).find(shown) ?? await visible('toolbar.group.global');
  const add = await visible('toolbar.new_session');
  const divider = await visible('toolbar.new_session.divider');
  assert(Math.abs(tools.rect.h - barHeight) < 1 && Math.abs(tools.rect.x + tools.rect.w - (bar.rect.x + bar.rect.w)) < 1, 'global tools occupy the far right edge');
  assert(Math.abs(add.rect.x - track.rect.x - track.rect.w - 4) < 1, 'new session immediately follows the tab track');
  assert(divider.rect.x >= add.rect.x + add.rect.w && tools.rect.x >= divider.rect.x + divider.rect.w, 'hairline divider separates new session from global tools');
  if (kind === 'host') assert(!await exists('workspace.plugin.rail'));
  await h.mouseMove(width - 8, height - 8);
  assert((await h.screenshot(join(out, name + '.png'))).ok);
  const snapshot = { name, kind, rail, header, collapse, titlebar, tabs };
  await writeFile(join(out, name + '.json'), JSON.stringify(snapshot, null, 2));
  report.scenes.push({ name, kind, rect: rail?.rect ?? null, header: header?.rect ?? null, collapse: collapse.rect, titlebar: titlebar.rect });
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
  await newPage('session.menu.notes'); await visible('notes.editor.web');
  const noteRail = await scene('04-note', 'note');
  const editor = await visible('notes.editor.web');
  // The title-bar control follows whichever rail owns the column: same slot,
  // same inset, but it now drives the notes sidebar card instead of the host list.
  await click('sidebar.collapse');
  await h.waitFor(async () => !await exists('notes.card.sidebar') || null, 6000);
  await key('b', { cmd: true, alt: true });
  assert.equal((await scene('05-note-restored', 'note')).id, noteRail.id);
  assert.equal((await visible('notes.editor.web')).id, editor.id);
  for (const [index, kind] of [[1, 'host'], [2, 'note']] as const) { await selectTab(index); await scene('06-switch-' + kind, kind); }
  width = 860; height = 630; assert((await h.resizeWindow(width, height)).ok);
  for (const [index, kind] of [[1, 'host'], [2, 'note']] as const) { await selectTab(index); await scene('07-narrow-' + kind, kind); }
  width = 1440; height = 900; assert((await h.resizeWindow(width, height)).ok);
  await selectTab(1); assert.equal((await scene('08-host-return', 'host')).id, host.id);
  await key('n', { cmd: true, alt: true });
  // The floating note is inset from the content card, so its geometry follows
  // the card rather than a hard-coded window offset.
  const floating = await visible('notes.floating');
  const card = await visible('workspace.pane');
  assert(Math.abs(floating.rect.w - 960) < 1 && Math.abs(floating.rect.h - card.rect.h) < 1, 'floating note keeps its width and matches the content card height: ' + JSON.stringify({ floating: floating.rect, card: card.rect }));
  assert(Math.abs(floating.rect.y - card.rect.y) < 1, 'floating note aligns with the content card top');
  // The panel is right-aligned inside the content slot at every rail width.
  assert(Math.abs(floating.rect.x + floating.rect.w - card.rect.x - card.rect.w) < 1, 'floating note aligns with the right edge of its content column: ' + JSON.stringify({ floating: floating.rect, card: card.rect }));
  assert.equal((await visible('notes.editor.web')).id, editor.id);
  assert(!await exists('notes.cards.backdrop'));
  assert(!await exists('workspace.plugin.rail'));
  await scene('09-host-with-float', 'host');
  await click('notes.floating.close');
  await selectTab(2); await visible('notes.workspace');
  await key('w', { cmd: true }); await visible('terminal.surface'); await scene('11-note-closed', 'host');
  report.checks.push('Host and Note split cards use the same x/y/width/height and title/control baselines.', 'Tab switching, collapse/restore and narrow resize preserve original nodes and WebKit editor slot.', 'Floating Note remains 960pt wide and matches the content height while the host sidebar remains active.');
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
