/** Real native regression: each root conversation owns its panel layout. */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, open, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const h = await import(join(prefix, 'share/zenit/harness/client.ts'));
const out = resolve(process.argv[2] ?? '/tmp/zerowork-root-layout-native');
await mkdir(out, { recursive: true });
const isolated = await realpath(await mkdtemp('/tmp/zw-root-layout-'));
const data = join(isolated, 'data'), rpc = join(isolated, 'rpc');
await mkdir(data); await mkdir(rpc); await mkdir(join(data, 'credentials'), { mode: 0o700 });
await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
await writeFile(join(isolated, '.zshrc'), "PS1='fixture%# '\n");
const server = createServer(async (req, res) => {
    assert.equal(req.headers.authorization, undefined, 'fixture must never receive credentials');
    if (req.method !== 'POST') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ data: [{ id: 'layout-fixture' }] })); return;
    }
    let raw = ''; for await (const part of req) raw += part;
    const request = JSON.parse(raw);
    const latest = request.messages.findLast((item: any) => item.role === 'user')?.content;
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.end('data: ' + JSON.stringify({ choices: [{ index: 0, delta: { content: 'Layout fixture: ' + String(latest) } }] }) + '\n\ndata: [DONE]\n\n');
});
server.listen(0, '127.0.0.1'); await once(server, 'listening');
const port = (server.address() as { port: number }).port;
const configPath = join(data, 'config.toml');
await writeFile(configPath, `[meta]\nconfig_revision=1\n[ui]\ntheme="dark"\nai_dock_preferred=false\nai_dock_width=480\n[ai]\ndefault_provider="local"\n[[ai.providers]]\nid="local"\nkind="openai_compat"\nendpoint="http://127.0.0.1:${port}/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="layout-fixture"\ncontext_window=32768\ndefault=true\n`);
process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
const log = await open(join(out, 'app.log'), 'w');
const app = spawn(join(prefix, 'bin/zerowork'), [], {
    env: { ...process.env, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0', ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel', OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '', ZDOTDIR: isolated },
    stdio: ['ignore', log.fd, log.fd],
});
const ended = once(app, 'close');
const shown = (n: any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? 1) > 0.01 && n.rect?.w > 0 && n.rect?.h > 0;
const flat = (n: any): any[] => Array.isArray(n) ? n.flatMap(flat) : n ? [n, ...(n.children ?? []).flatMap(flat)] : [];
const nodes = async (id: string) => (await h.query(id)).filter(shown);
const visible = async (id: string) => h.waitFor(async () => (await nodes(id))[0] ?? null, 10000);
const hidden = async (id: string) => h.waitFor(async () => !(await nodes(id)).length || null, 10000);
const report: any = { status: 'running', checks: [], captures: [], pid: app.pid };
const click = async (id: string) => { report.lastAction = id; await visible(id); assert((await h.clickTestId(id)).ok, id); };
const cap = async (name: string) => {
    await h.mouseMove(5, 300); await h.sleep(150);
    const path = join(out, name + '.png'); assert((await h.screenshot(path)).ok);
    report.captures.push(path);
};
const docked = async () => {
    await visible('workspace.ai_dock'); await hidden('ai.float.drag');
    const panel = await visible('ai.panel'), slot = await visible('workspace.ai_dock.slot');
    assert(Math.abs(panel.rect.w - slot.rect.w) < 2, 'docked card fills its own slot');
    return panel.rect;
};
const floating = async () => {
    await hidden('workspace.ai_dock'); await visible('ai.float.drag');
    return (await visible('ai.panel')).rect;
};
const dockRight = async () => {
    const brand = (await visible('ai.brand')).rect, area = (await visible('workspace.content.row')).rect;
    const px = brand.x + brand.w / 2, py = brand.y + brand.h / 2;
    await h.mouseMove(px, py); await h.mouseDown(px, py);
    await h.mouseMove(px + 8, py); await h.mouseMove(area.x + area.w - 6, area.y + area.h / 2); await h.mouseUp(area.x + area.w - 6, area.y + area.h / 2);
    await visible('workspace.ai_dock');
};
const maximized = async () => {
    await hidden('workspace.ai_dock');
    return h.waitFor(async () => {
        const [panel, row] = await Promise.all([visible('ai.panel'), visible('workspace.content.row')]);
        return panel.rect.w >= row.rect.w - 20 ? panel.rect : null;
    }, 10000);
};
const roots = async () => {
    await click('ai.sessions'); const menu = await visible('ai.sessions.menu');
    const ids = flat(menu).map((n: any) => n.test_id).filter((id: string) => /^ai\.session\.row\.\d+$/.test(id ?? '')).map((id: string) => Number(id.split('.').at(-1)));
    await click('ai.sessions'); await hidden('ai.sessions.menu'); return [...new Set<number>(ids)];
};
const confirm = async () => {
    await h.sleep(150);
    if ((await nodes('ai.session.close.accept')).length) await click('ai.session.close.accept');
    await hidden('ai.session.close.accept');
};
const send = async (label: string) => {
    await click('ai.prompt'); await h.type_(label); await click('ai.send');
    await h.waitFor(async () => flat(await h.query('ai.message.user.text')).some((n: any) => shown(n) && n.text?.includes(label)) || null, 15000);
    await hidden('ai.stop');
};
const newRoot = async () => { await click('ai.session.new'); await confirm(); await visible('ai.prompt'); };
const restore = async (id: number) => {
    await click('ai.sessions'); await click('ai.session.jump.' + id); await click('ai.history.restore'); await confirm();
    await hidden('ai.sessions.menu'); await hidden('ai.history.restore'); await visible('ai.prompt');
};
try {
    await h.waitForServerReady(60000);
    assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), app.pid);
    await h.resizeWindow(1440, 900); await click('workspace.empty.local'); await visible('terminal.surface'); await click('ai.strip');
    const firstTab = flat(await h.query('tabs.strip')).find((n: any) => /^tabs\.tab\.\d+$/.test(n.test_id ?? '')).test_id;
    await send('ROOT_LAYOUT_A'); const [a] = await roots(); assert(a);
    await dockRight(); const aDock = await docked(); await cap('01-root-a-docked');
    await newRoot(); const bInitial = await floating(); assert(bInitial.w < 800, 'new root does not inherit A docking');
    await send('ROOT_LAYOUT_B'); const b = (await roots()).find(id => id !== a); assert(b);
    await click('ai.maximize'); await maximized(); await cap('02-root-b-maximized');
    await restore(a); const restoredA = await docked(); assert(Math.abs(restoredA.w - aDock.w) < 1, 'A retains its dock width'); await cap('03-root-a-restored');
    await restore(b); await maximized(); await cap('04-root-b-restored');
    report.checks.push('Two roots on the same terminal independently retain A docking and B maximization through explicit end/restore.');
    await newRoot(); const cRect = await floating(); assert(cRect.w < 800, 'new root does not inherit B maximization');
    await send('ROOT_LAYOUT_C'); const c = (await roots()).find(id => id !== a && id !== b); assert(c);
    await cap('05-new-root-c-normal');
    await click('ai.close'); await click('toolbar.new_session'); await click('session.menu.local'); await visible('terminal.surface'); await click('ai.strip');
    const newTab = flat(await h.query('tabs.strip')).find((n: any) => /^tabs\.tab\.\d+$/.test(n.test_id ?? '') && n.test_id !== firstTab).test_id;
    await floating(); await send('ROOT_LAYOUT_D'); await dockRight(); await docked();
    await click(firstTab); await floating();
    assert((await h.inputState('ai.prompt')).buffer === '', 'C draft remains independent');
    await click(newTab); await docked(); await cap('06-second-tab-docked');
    await click(firstTab); await floating(); await restore(b); await maximized(); await cap('07-first-tab-root-b-maximized');
    report.checks.push('Across terminal tabs, D stays docked while C stays normal and restoring B restores its maximized layout.');
    assert.match(await readFile(configPath, 'utf8'), /^ai_dock_preferred\s*=\s*false$/m, 'root docking never changes the global new-root default');
    assert.match(await readFile(configPath, 'utf8'), /^ai_dock_width\s*=\s*480$/m, 'root layout never changes the global dock-width default');
    report.checks.push('Per-root layout changes leave the legacy global defaults untouched.');
    report.status = 'passed';
} catch (error) {
    report.status = 'failed'; report.error = String(error); process.exitCode = 1; await cap('failure').catch(() => {});
} finally {
    app.kill('SIGTERM'); await ended.catch(() => {});
    server.closeAllConnections(); await new Promise<void>(done => server.close(() => done()));
    await log.close(); await writeFile(join(out, 'report.json'), JSON.stringify(report, null, 2));
    await rm(isolated, { recursive: true, force: true });
}
console.log(JSON.stringify(report, null, 2));
