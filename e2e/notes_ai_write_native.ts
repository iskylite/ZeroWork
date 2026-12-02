/** Native AI note-write acceptance with an isolated app and loopback Provider.
 * ZW_AI_TEST_PREFIX=/tmp/zw-notes-ai-build node e2e/notes_ai_write_native.ts /tmp/evidence
 */
import assert from 'node:assert/strict';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createServer, type ServerResponse } from 'node:http';
import { mkdir, mkdtemp, open, readFile, readdir, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const out = resolve(process.argv[2] ?? '/tmp/zw-notes-ai-write-evidence');
const root = await realpath(await mkdtemp('/tmp/zw-notes-ai-write-'));
const data = join(root, 'data'), rpc = join(root, 'rpc'), shell = join(root, 'shell');
const library = '11111111111111111111111111111111';
const original = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', locked = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const libraryPath = join(data, 'notes/libraries', library), records = join(libraryPath, 'documents');
const initialBody = '# 原始笔记\n\n必须保留的正文。\n';
const updatedBody = '# AI 更新\n\n通过原生笔记工具更新的内容。\n';
const createdBody = '# AI 新笔记\n\n创建时一次性填充的完整正文。\n';
const lockedBody = '这篇只读笔记必须保持原样。';
const prompts = ['NOTE_WRITE_CONFIRM', 'NOTE_WRITE_AUTO'];
const requests: any[] = [];
const observed: Record<string, any> = {};
const report: any = { status: 'running', checks: [], out };
let fixtureFailure: unknown;
let createdId: string | undefined;
let initialRevision: number | undefined;

const wire = (name: string) => name.replaceAll('_', '_u').replaceAll('.', '__');
const frame = (delta: object, finish_reason?: string) => 'data: ' + JSON.stringify({ choices: [{ index: 0, delta, finish_reason }] }) + '\n\n';
const done = 'data: [DONE]\n\n';
function emit(res: ServerResponse, id: string, name: string, args: object) {
  res.end(frame({ tool_calls: [{ index: 0, id, type: 'function', function: { name: wire(name), arguments: JSON.stringify(args) } }] }, 'tool_calls') + done);
}
function parseResult(content: string) {
  const envelope = JSON.parse(content);
  for (const block of envelope.content ?? []) {
    if (block.type === 'structured' || block.type === 'text') {
      try { return { envelope, body: JSON.parse(block.text) }; } catch {}
    }
  }
  return { envelope, body: envelope };
}
function succeeded(result: ReturnType<typeof parseResult>) {
  assert.equal(result.envelope.status, 'succeeded', JSON.stringify(result));
  return result.body;
}
function rejected(result: ReturnType<typeof parseResult>, reason: string) {
  assert.notEqual(result.envelope.status, 'succeeded', JSON.stringify(result));
  assert(JSON.stringify(result).includes(reason), JSON.stringify(result));
  assert.equal(result.envelope.receipt?.side_effect_started ?? false, false);
}

const server = createServer(async (req, res) => {
  if (req.method !== 'POST') return res.end('{"data":[{"id":"notes-write-fixture"}]}');
  try {
    let raw = '';
    for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    if (!body.tools?.length) return res.end(frame({ content: '笔记工具验证' }, 'stop') + done);
    requests.push(body);
    const definitions = new Set(body.tools.map((tool: any) => tool.function.name));
    for (const name of ['host.notes_list', 'host.notes_read', 'host.notes_create', 'host.notes_update']) assert(definitions.has(wire(name)), 'Missing ' + name);
    for (const name of ['host.notes_delete', 'host.notes_delete_library', 'host.notes_create_library']) assert(!definitions.has(wire(name)), 'Unexpected ' + name);
    const start = body.messages.findLastIndex((m: any) => m.role === 'user' && prompts.includes(m.content));
    assert(start >= 0, 'Expected a fixture task');
    const prompt = body.messages[start].content;
    const results = new Map<string, ReturnType<typeof parseResult>>(body.messages.slice(start + 1)
      .filter((m: any) => m.role === 'tool').map((m: any) => [m.tool_call_id, parseResult(m.content)]));
    for (const [id, result] of results) observed[id] = result;
    if (prompt === 'NOTE_WRITE_CONFIRM') {
      if (!results.has('confirm-create')) return emit(res, 'confirm-create', 'host.notes_create', {
        library_id: library, title: 'AI 新笔记', body_md: createdBody,
      });
      const receipt = succeeded(results.get('confirm-create')!);
      assert.equal(receipt.library_id, library);
      assert.equal(receipt.revision, 1);
      assert.match(receipt.note_id, /^[a-f0-9]{32}$/);
      createdId = receipt.note_id;
      return res.end(frame({ content: 'NOTE_WRITE_CONFIRM_DONE' }, 'stop') + done);
    }
    if (!results.has('auto-read')) return emit(res, 'auto-read', 'host.notes_read', { note_id: original });
    if (!results.has('auto-update')) {
      const before = succeeded(results.get('auto-read')!);
      assert.equal(before.body_md, initialBody);
      assert.equal(before.ai_writable, true);
      assert.equal(before.read_only, false);
      initialRevision = before.revision;
      return emit(res, 'auto-update', 'host.notes_update', {
        library_id: library, note_id: original, expected_revision: before.revision, title: 'AI 更新标题', body_md: updatedBody,
      });
    }
    const receipt = succeeded(results.get('auto-update')!);
    assert.equal(receipt.revision, initialRevision! + 1);
    if (!results.has('stale-update')) return emit(res, 'stale-update', 'host.notes_update', {
      library_id: library, note_id: original, expected_revision: initialRevision, title: '禁止覆盖', body_md: '过期版本不能覆盖',
    });
    rejected(results.get('stale-update')!, 'RevisionChanged');
    if (!results.has('locked-update')) return emit(res, 'locked-update', 'host.notes_update', {
      library_id: library, note_id: locked, expected_revision: 1, title: '禁止更改只读', body_md: '只读笔记不能更新',
    });
    rejected(results.get('locked-update')!, 'ReadOnly');
    if (!results.has('verify-read')) return emit(res, 'verify-read', 'host.notes_read', { note_id: original, expected_revision: receipt.revision });
    assert.equal(succeeded(results.get('verify-read')!).body_md, updatedBody);
    res.end(frame({ content: 'NOTE_WRITE_AUTO_DONE' }, 'stop') + done);
  } catch (error) {
    fixtureFailure = error;
    if (!res.headersSent) res.writeHead(500);
    res.end();
  }
});

await new Promise<void>(ready => server.listen(0, '127.0.0.1', ready));
const address = server.address();
assert(address && typeof address !== 'string');
for (const dir of [out, rpc, shell, records, join(data, 'credentials')]) await mkdir(dir, { recursive: true, mode: 0o700 });
await writeFile(join(data, 'credentials/.local-storage'), '1', { mode: 0o600 });
await writeFile(join(shell, '.zshrc'), "PS1='note-write-fixture%# '\n");
await writeFile(join(data, 'config.toml'), `[meta]\nconfig_revision=1\n[ui]\ntheme="light"\n[updates]\nauto_check=false\n[ai]\ndefault_provider="notes-write"\npermission_mode="confirm"\nstep_display="expanded"\n[[ai.providers]]\nid="notes-write"\nkind="openai_compat"\nendpoint="http://127.0.0.1:${address.port}/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="notes-write-fixture"\ncontext_window=200000\ndefault=true\nvision=false\n`);
await writeFile(join(libraryPath, 'library.json'), JSON.stringify({ id: library, name: '工作', ai_readable: true, ai_writable: true, folders: [] }));
for (const [id, title, body_md, read_only, updated_at] of [
  [original, '原始标题', initialBody, false, 1796202044000],
  [locked, '只读笔记', lockedBody, true, 1796181999000],
] as const) await writeFile(join(records, id + '.json'), JSON.stringify({ id, library_id: library, folder_id: null, title, body_md, read_only, revision: 1, created_at: 1796181999000, updated_at }));
const home = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript', '-e', 'ObjC.import("Foundation"); ObjC.unwrap($.NSHomeDirectory())'],
  { encoding: 'utf8', env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root } }).trim();
assert.equal(await realpath(home), root);
process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const log = await open(join(out, 'app.log'), 'w');
let app: ChildProcess | undefined;
let ended: Promise<void> | undefined;
const shown = (n: any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? n.opacity ?? 1) > 0 && n.rect?.w > 0 && n.rect?.h > 0;
const flatten = (v: any): any[] => Array.isArray(v) ? v.flatMap(flatten) : v ? [v, ...flatten(v.children ?? [])] : [];
const text = (v: any) => flatten(v).map(n => n.text ?? '').join(' ');
const visible = (id: string) => h.waitFor(async () => {
  if (fixtureFailure) throw fixtureFailure;
  return (await h.query(id)).find(shown) ?? null;
}, 20000);
const click = async (id: string) => {
  report.phase = 'click ' + id;
  const n = await visible(id);
  assert((await h.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2)).ok, id);
};
const alive = () => app?.exitCode === null && app.signalCode === null;
const record = async (id: string) => JSON.parse(await readFile(join(records, id + '.json'), 'utf8'));
const capture = async (name: string) => assert((await h.screenshot(join(out, name + '.png'))).ok);
async function submit(prompt: string) {
  await click('ai.prompt');
  await h.type_(prompt);
  await click('ai.send');
}
async function completed(marker: string, auto = false) {
  await h.waitFor(async () => {
    if (fixtureFailure) throw fixtureFailure;
    if (auto) assert(!(await h.query('ai.interaction.approve')).some(shown), 'Auto mode must not request approval');
    return text(await h.query('ai.panel')).includes(marker) && !(await h.query('ai.stop')).some(shown) || null;
  }, 30000);
}
async function quit() {
  if (!alive()) return;
  if (flatten(await h.query('ai.stop').catch(() => [])).some(shown)) await click('ai.stop');
  assert((await h.request('POST', '/zerowork/windows', { action: 'quit' })).ok);
  const deadline = Date.now() + 15000;
  while (alive() && Date.now() < deadline) {
    for (const id of ['local.close.accept', 'session.close.accept']) if (flatten(await h.query(id).catch(() => [])).some(shown)) await click(id);
    await Promise.race([ended, h.sleep(100)]);
  }
  assert.equal(app!.exitCode, 0, 'The fixture app must exit normally');
}

try {
  const binary = join(prefix, 'bin/zerowork');
  report.binary_sha256 = createHash('sha256').update(await readFile(binary)).digest('hex');
  app = spawn(binary, [], { cwd: root, env: { ...process.env, HOME: root, CFFIXED_USER_HOME: root,
    ZEROWORK_DATA_DIR: data, ZDOTDIR: shell, ZEROWORK_AUTOCONNECT: '0', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel',
    ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '' }, stdio: ['ignore', log.fd, log.fd] });
  ended = new Promise<void>((ok, fail) => { app!.once('close', () => ok()); app!.once('error', fail); });
  void ended.catch(() => {});
  await h.waitForServerReady(30000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
  assert((await h.resizeWindow(1440, 1000)).ok);
  await click('workspace.empty.local');
  await visible('terminal.surface');
  assert((await h.key('n', { cmd: true, alt: true })).ok);
  await visible('notes.floating');
  const input = await visible('notes.editor.active');
  assert.equal((await h.inputState('notes.editor.active')).buffer, initialBody);
  await click('ai.strip');
  await submit('NOTE_WRITE_CONFIRM');
  await visible('ai.interaction.approve');
  assert(text(await h.query('ai.panel')).includes('工作 / AI 新笔记'));
  assert.equal((await readdir(records)).length, 2, 'No note is created while approval is pending');
  await capture('01-create-awaiting-approval');
  await click('ai.interaction.approve');
  await completed('NOTE_WRITE_CONFIRM_DONE');
  assert(createdId);
  assert.equal((await record(createdId)).body_md, createdBody);
  assert.equal((await record(createdId)).title, 'AI 新笔记');
  await click('ai.collapse');
  await click('notes.breadcrumb.open-tree');
  await h.waitFor(async () => (await h.query('notes.document.select')).some((n: any) => shown(n) && text(n).includes('AI 新笔记')) || null, 10000);
  await capture('02-created-note-tree');
  assert((await h.key('escape')).ok);
  assert.equal((await visible('notes.editor.active')).id, input.id);
  assert.equal((await h.inputState('notes.editor.active')).buffer, initialBody);
  report.checks.push('Confirm mode does not write before approval; approval creates one filled note and refreshes the existing native tree.');

  await click('ai.strip');
  await click('ai.composer.permission');
  await click('ai.permission.auto');
  await submit('NOTE_WRITE_AUTO');
  await completed('NOTE_WRITE_AUTO_DONE', true);
  await h.waitFor(async () => (await h.inputState('notes.editor.active')).buffer === updatedBody || null, 10000);
  assert.equal((await visible('notes.editor.active')).id, input.id, 'AI edits retain the original native editor');
  assert(text(await h.query('notes.title')).includes('AI 更新标题'));
  assert.equal((await record(original)).body_md, updatedBody);
  assert.equal((await record(original)).revision, 2);
  assert.equal((await record(locked)).body_md, lockedBody);
  assert.equal((await record(locked)).revision, 1);
  assert.equal((await record(locked)).read_only, true);
  assert.equal((await readdir(records)).length, 3);
  report.checks.push('Auto mode updates the open note without approval; native title and body refresh while the original editor remains mounted.');
  report.checks.push('Stale-revision and read-only updates are rejected; both stored contents and the live canvas retain the successful version.');
  await capture('03-auto-results');
  await click('ai.collapse');
  await h.waitFor(async () => !flatten(await h.query('ai.panel')).some(shown) || null, 10000);
  await capture('04-updated-live-note');
  await writeFile(join(out, 'updated-notes.json'), JSON.stringify(await h.query('notes.floating'), null, 2));
  await quit();
  report.status = 'passed';
} catch (error) {
  report.status = 'failed';
  report.error = String(error);
  report.fixture_error = fixtureFailure ? String(fixtureFailure) : undefined;
  if (alive()) {
    await capture('failure').catch(() => {});
    await writeFile(join(out, 'failure-ai.json'), JSON.stringify(await h.query('ai.panel').catch(() => []), null, 2));
  }
} finally {
  try { await quit(); } catch (error) { report.quit_error = String(error); }
  if (alive()) { app!.kill('SIGTERM'); await Promise.race([ended, h.sleep(3000)]); }
  report.app_exit = app?.exitCode ?? null;
  if (report.app_exit !== 0) report.status = 'failed';
  server.closeAllConnections();
  await new Promise<void>(closed => server.close(() => closed()));
  await log.close();
  report.results = observed;
  await writeFile(join(out, 'requests.json'), JSON.stringify(requests, null, 2));
  await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
  if (!alive()) await rm(root, { recursive: true, force: true });
  console.log(JSON.stringify({ status: report.status, checks: report.checks, error: report.error, out }));
  if (report.status !== 'passed') process.exitCode = 1;
}
