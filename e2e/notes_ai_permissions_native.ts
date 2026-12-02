/** Native library AI permissions; all data and processes belong to this fixture.
 * ZW_NOTES_TEST_PREFIX=/tmp/build node e2e/notes_ai_permissions_native.ts /tmp/evidence
 */
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.env.ZW_NOTES_TEST_PREFIX ?? 'zig-out');
const out = resolve(process.argv[2] ?? '/tmp/zw-notes-ai-permissions-evidence');
const root = await realpath(await mkdtemp('/tmp/zw-notes-ai-permissions-'));
const data = join(root, 'data');
const library = '11111111111111111111111111111111';
const record = join(data, 'notes/libraries', library, 'library.json');
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const report: any = { status: 'running', checks: [], geometry: {} };
const shown = (n: any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? n.opacity ?? 1) > 0 && n.rect?.w > 0 && n.rect?.h > 0;
const flatten = (v: any): any[] => Array.isArray(v) ? v.flatMap(flatten) : v && typeof v === 'object' ? [v, ...flatten(v.children ?? [])] : [];
const visible = (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, 10000);
const clickNode = async (n: any) => assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok);
const click = async (id: string) => { report.phase = 'click ' + id; await clickNode(await visible(id)); };
let app: ChildProcess | undefined, ended: Promise<void> | undefined, log = '';

async function launch(label: string) {
  const rpc = join(root, 'rpc-' + label);
  await mkdir(rpc);
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  log = '';
  app = spawn(join(prefix, 'bin/zerowork'), [], { cwd: root, env: {
    ...process.env, HOME: root, CFFIXED_USER_HOME: root, ZEROWORK_DATA_DIR: data,
    ZEROWORK_AUTOCONNECT: '0', ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1',
    ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '',
  }, stdio: ['ignore', 'ignore', 'pipe'] });
  app.stderr?.on('data', chunk => { log += String(chunk); });
  ended = new Promise<void>((ok, fail) => { app!.once('close', () => ok()); app!.once('error', fail); });
  void ended.catch(() => {});
  await h.waitForServerReady(30000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
  assert((await h.resizeWindow(1100, 760)).ok);
  await click('toolbar.new_session'); await click('session.menu.notes'); await visible('notes.workspace');
}
async function quit() {
  if (!app || app.exitCode !== null || app.signalCode !== null) return;
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  await Promise.race([ended, h.sleep(15000)]);
  assert.equal(app.exitCode, 0, 'fixture quits normally');
  assert.equal(app.signalCode, null);
  app = undefined;
}
async function settings() {
  const row = await visible('notes.directory.row');
  assert((await h.mouseMove(row.rect.x + 20, row.rect.y + row.rect.h / 2)).ok);
  await click('notes.directory.more');
  // The Menu owns keyboard focus; its first item is library settings. Avoid
  // serializing the full app tree, which can exceed the harness result budget.
  assert((await h.key('enter')).ok);
  await visible('notes.settings.ai-write-toggle');
}
async function permission(read: boolean, write: boolean) {
  await h.waitFor(async () => {
    const value = JSON.parse(await readFile(record, 'utf8'));
    return value.ai_readable === read && (value.ai_writable ?? false) === write ? value : null;
  }, 5000);
}
async function capture(label: string) {
  const popup = await visible('notes.library.settings.popover');
  const read = await visible('notes.settings.ai-toggle'), write = await visible('notes.settings.ai-write-toggle');
  assert(write.rect.y >= read.rect.y + read.rect.h + 10, 'permission rows do not overlap');
  for (const n of [read, write]) {
    assert(n.rect.x >= popup.rect.x && n.rect.y >= popup.rect.y);
    assert(n.rect.x + n.rect.w <= popup.rect.x + popup.rect.w + 1);
    assert(n.rect.y + n.rect.h <= popup.rect.y + popup.rect.h + 1);
  }
  assert(flatten(popup).some(n => n.text === '允许 AI 创建和更新'), 'write permission label is visible');
  report.geometry[label] = { popup: popup.rect, read: read.rect, write: write.rect };
  assert((await h.screenshot(join(out, label + '.png'))).ok);
}
try {
  await mkdir(out, { recursive: true });
  await mkdir(join(data, 'credentials'), { recursive: true, mode: 0o700 });
  await writeFile(join(data, 'credentials/.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[ui]\ntheme="light"\n[updates]\nauto_check=false\n');
  await mkdir(join(data, 'notes/libraries', library, 'documents'), { recursive: true });
  await writeFile(record, JSON.stringify({ id: library, name: '工作笔记', ai_readable: true, folders: [] }));
  await launch('legacy'); await settings(); await permission(true, false); await capture('01-read-only');
  report.checks.push('legacy read permission does not grant write access');
  await click('notes.settings.ai-toggle'); await permission(false, false);
  await click('notes.settings.ai-write-toggle'); await permission(true, true); await capture('02-read-write');
  report.checks.push('enabling write immediately enables read and persists both');
  await click('notes.settings.ai-write-toggle'); await permission(true, false);
  report.checks.push('disabling write retains read permission');
  await click('notes.settings.ai-write-toggle'); await permission(true, true);
  await click('notes.settings.close'); await settings(); await permission(true, true);
  assert((await h.resizeWindow(720, 560)).ok); await capture('03-compact');
  await click('notes.settings.close'); await quit();
  await launch('restored'); await settings(); await permission(true, true); await capture('04-restored');
  await click('notes.settings.ai-write-toggle'); await permission(true, false);
  await click('notes.settings.ai-write-toggle'); await permission(true, true);
  report.checks.push('reopened and restarted controls reflect persisted permissions');
  await click('notes.settings.ai-toggle'); await permission(false, false); await capture('05-revoked');
  report.checks.push('disabling read immediately revokes write as well');
  await click('notes.settings.close'); await quit();
  report.status = 'passed';
} catch (error) {
  report.status = 'failed'; report.error = String(error); report.log = log;
  if (app?.exitCode === null && app.signalCode === null) await h.screenshot(join(out, 'failure.png')).catch(() => {});
  throw error;
} finally {
  try { await quit(); } catch (error) { report.cleanup = String(error); }
  if (app?.exitCode === null && app.signalCode === null) { app.kill('SIGTERM'); await Promise.race([ended, h.sleep(5000)]); }
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  if (!app || app.exitCode !== null || app.signalCode !== null) await rm(root, { recursive: true, force: true });
}
console.log(JSON.stringify({ status: report.status, checks: report.checks, out }));
