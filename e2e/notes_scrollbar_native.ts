/** Long native Note code rows, real scrollbar and local horizontal pan.
 * node e2e/notes_scrollbar_native.ts <test-prefix> <evidence-directory>
 * Uses only an owned background process and private home/data/RPC directories.
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtemp, mkdir, open, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.argv[2] ?? 'zig-out');
const out = resolve(process.argv[3] ?? '/tmp/zw-notes-scrollbar-evidence');
await mkdir(out, { recursive: true });
const root = await realpath(await mkdtemp('/tmp/zw-notes-scrollbar-'));
const data = join(root, 'data'), rpc = join(root, 'rpc'), shell = join(root, 'shell');
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const shown = (n: any) => n?.rect?.w > 0 && n.rect.h > 0 && !n.hidden && n.visible !== false && (n.effective_opacity ?? 1) > 0;
const visible = (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, 15000);
const click = async (id: string) => { const n = await visible(id); assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok); };
const press = async (key: string, mods?: any) => assert((await h.key(key, mods)).ok);
function codeRun(node: any): any {
  if (typeof node.text === 'string' && node.text.startsWith('comput')) return node;
  for (const child of node.children ?? []) { const run = codeRun(child); if (run) return run; }
}
function descendants(node: any): any[] { return [node, ...(node.children ?? []).flatMap(descendants)]; }
function scrollOffset(editor: any): number {
  const list = descendants(editor).find(node => node.component === 'VirtualList');
  assert(list?.children?.[0], 'native editor owns a VirtualList content node');
  return -(list.children[0].translate_y ?? 0);
}
const editorId = 'notes.editor.active';
const source = '## DCU 测试\n\n```txt\n' + Array.from({ length: 120 }, (_, i) =>
  `comput${String(i).padStart(3, '0')},1,72,2026-12-02T15:38:22,WR00R2L6,59904,1152,1,1,9.70,14.77,19.5072,0.7572,860.9690872,BENCHMARK_RESIDUAL_ERROR,Tflops,`.repeat(2)
).join('\n') + '\n```\n\n### 单机测试后 RAS\n\n保留后续章节。\n';
const library = '11111111111111111111111111111111', note = '22222222222222222222222222222222';
const noteFile = join(data, 'notes', 'libraries', library, 'documents', note + '.json');
let app: ReturnType<typeof spawn> | undefined, appExit: Promise<any> | undefined;
const report: any = { passed: false, captures: [], checks: [] };
const log = await open(join(out, 'app.log'), 'w');

async function assertSource() {
  await press('s', { cmd: true });
  assert.equal(JSON.parse(await readFile(noteFile, 'utf8')).body_md, source, 'scroll, wrap and pan preserve complete source');
}
async function top() {
  await click(editorId); await press('up', { cmd: true });
  await visible('notes.code.block.wrap'); await assertSource();
}
async function capture(name: string, unwrapped: boolean) {
  const editor = await visible(editorId);
  const before = scrollOffset(editor);
  assert((await h.scrollAt(editor.rect.x + 60, editor.rect.y + Math.min(100, editor.rect.h / 2), 0, -420)).ok);
  await h.waitFor(async () => scrollOffset(await visible(editorId)) > before + 20 || null, 8000);
  // Keep the real overlay thumb active rather than capturing after fade-out.
  await h.mouseMove(editor.rect.x + editor.rect.w - 6, editor.rect.y + editor.rect.h / 2);
  await h.sleep(100);
  const cells = (await h.query('textarea.cell')).filter(shown);
  if (unwrapped) {
    assert(cells.length > 0, 'no-wrap code uses native locally panning cells');
    for (const cell of cells) assert(cell.rect.x + cell.rect.w <= editor.rect.x + editor.rect.w - 14, 'painted code viewport ends before scrollbar channel');
    const first = cells.find((cell: any) => cell.rect.y >= editor.rect.y + 4 && cell.rect.y + cell.rect.h <= editor.rect.y + editor.rect.h - 4);
    assert(first, 'horizontal pan targets a visible code row, excluding overscan');
    const initialRun = codeRun(first); assert(initialRun?.rect, 'long code has a native text run');
    assert((await h.scrollAt(first.rect.x + 30, first.rect.y + first.rect.h / 2, -750, 0)).ok);
    await h.waitFor(async () => (await h.query('textarea.cell')).filter(shown).some((cell: any) => {
      const run = codeRun(cell);
      return run?.text === initialRun.text && run.rect.x < initialRun.rect.x - 100;
    }) || null, 8000);
    await assertSource();
    report.checks.push(name + ': horizontal pan stays local and keeps source unchanged');
  }
  await assertSource();
  assert((await h.screenshot(join(out, name + '.png'))).ok);
  const finalEditor = await visible(editorId);
  await writeFile(join(out, name + '.json'), JSON.stringify({ editor: finalEditor, scroll_y: scrollOffset(finalEditor), source_bytes: Buffer.byteLength(source), cells, stats: await h.stats() }, null, 2));
  report.captures.push(name);
}

try {
  await Promise.all([mkdir(data, { mode: 0o700 }), mkdir(rpc, { mode: 0o700 }), mkdir(shell, { mode: 0o700 })]);
  const home = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())'], { encoding: 'utf8', env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root } }).trim();
  assert.equal(await realpath(home), root, 'Foundation uses private fixture home');
  await mkdir(join(data, 'credentials'), { mode: 0o700 }); await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n[ui]\ntheme="sauber"\n[updates]\nauto_check=false\n');
  await writeFile(join(shell, '.zshrc'), "PS1='notes-scrollbar%# '\n");
  const documents = join(data, 'notes', 'libraries', library, 'documents');
  await mkdir(documents, { recursive: true });
  await writeFile(join(documents, '..', 'library.json'), JSON.stringify({ id: library, name: '项目', ai_readable: false, access_revision: 1, revision: 1, folders: [], deleted_at: null }));
  await writeFile(join(documents, note + '.json'), JSON.stringify({ schema_version: 1, id: note, library_id: library, folder_id: null, title: '山东历城项目', body_md: source, revision: 1, read_only: false, created_at: 1796181999000, updated_at: 1796181999000, deleted_at: null }));
  await writeFile(join(data, 'notes', 'libraries', 'last-document.json'), JSON.stringify({ library_id: library, note_id: note }));
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  app = spawn(join(prefix, 'bin/zerowork'), [], { cwd: root, env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0', ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', ZDOTDIR: shell, OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '' }, stdio: ['ignore', log.fd, log.fd] });
  appExit = new Promise(resolve => app!.once('close', resolve));
  await h.waitForServerReady(30000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
  assert((await h.resizeWindow(1440, 900)).ok);
  await click('toolbar.new_session'); await click('session.menu.notes');
  await visible(editorId); await top(); await capture('main-wrap', false);
  await top(); await click('notes.code.block.wrap'); await capture('main-nowrap', true);
  await click('toolbar.new_session'); await click('session.menu.local'); await visible('terminal.surface');
  await press('n', { cmd: true, alt: true }); await visible('notes.floating');
  await top(); await capture('float-nowrap', true);
  await top(); await click('notes.code.block.wrap'); await capture('float-wrap', false);
  assert((await h.resizeWindow(920, 700)).ok); await top(); await capture('float-narrow-wrap', false);
  report.checks.push('Main and unchanged floating Note: actual long-code vertical scroll, wrap on/off and narrow window');
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  await Promise.race([appExit, h.sleep(15000)]);
  assert.equal(app.exitCode, 0, 'normal native quit');
  assert.equal(JSON.parse(await readFile(noteFile, 'utf8')).body_md, source, 'normal quit flushes the complete unchanged long document');
  report.passed = true;
} catch (error) {
  report.error = error instanceof Error ? error.stack : String(error); process.exitCode = 1;
  if (app?.exitCode === null) await h.screenshot(join(out, 'failure.png')).catch(() => {});
} finally {
  if (app?.exitCode === null && app.signalCode === null) app.kill('SIGTERM');
  if (appExit) await appExit;
  await log.close(); await rm(root, { recursive: true, force: true });
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report));
}
