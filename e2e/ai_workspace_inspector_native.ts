/** Native, background-only local-workspace acceptance for attached assistants.
 * Build with -Dtest-mode=true. No production provider, SSH, real Keychain, saved user
 * preferences or system-wide UI scripting. Fixtures are removed on exit. */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createServer } from 'node:http';
import { join, resolve } from 'node:path';

const workspaceReadMode = process.argv.find(arg => arg.startsWith('--workspace-read='))?.split('=')[1] ?? 'local';
assert(['local','ssh','sftp','kvm','group-sftp'].includes(workspaceReadMode));
const workspacePrompt = 'Read and list my explicitly selected Mac project';
const workspaceReceipt = 'MAC_WORKSPACE_READ_CONFIRMED';
const workspaceObserved = new Set<string>();
let sshPeer: ReturnType<typeof spawn> | undefined;
let sshStopped: Promise<unknown> | undefined;

const referenceLight = process.argv.includes('--reference-light');

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-inspector-')));
let child: ReturnType<typeof spawn> | undefined;
let shutdown: Promise<unknown> | undefined;
let log = '';
const frame = (content:string) => 'data: ' + JSON.stringify({choices:[{index:0,delta:{content}}]}) + '\n\n';
const fixtureErrors: string[] = [];
const server = createServer(async (req,res) => {
  try {
    if (req.method !== 'POST') { res.setHeader('content-type','application/json'); res.end(JSON.stringify({data:[{id:'fixture'}]})); return; }
    let raw = ''; for await (const data of req) raw += data;
    const body = JSON.parse(raw);
    const messageEnvelope = JSON.stringify(body.messages || []);
    assert(!messageEnvelope.includes('preview-fixture.png') && !messageEnvelope.includes('data:image/'), 'opening an image must not attach it or send its path to the model');
    const user = body.messages?.filter((m:any) => m.role === 'user') || [];
    const wire = JSON.stringify(user);
    const lastUser = user.at(-1)?.content;
    if (workspaceReadMode && user.some((item:any) => item.content === workspacePrompt) && body.tools?.length) {
      const project = join(root, 'Example');
      const scoped = ['sftp','kvm','group-sftp'].includes(workspaceReadMode);
      const names = body.tools.map((item:any)=>item.function.name);
      const context = 'host__get_ucurrent_ucontext', read = 'host__local_uread_utext';
      const list = 'host__local_ulist_ufiles', search = 'host__local_usearch_utext';
      for (const name of [context, read, list, search]) assert(names.includes(name), 'Missing local workspace capability: '+name);
      const system = body.messages.filter((m:any) => m.role === 'system').map((m:any) => m.content).join(' ');
      assert(system.includes(project), 'Provider did not receive the selected workspace snapshot');
      if (scoped) {
        assert(system.includes('selected_root'));
        assert(!system.includes('selected_root_read_only'));
        assert(names.includes('host__local_uwrite_utext'), 'A selected Mac root also exposes scoped writes');
        assert(!names.includes('host__run_uin_uterminal'));
        assert(!names.includes('run_command'));
      }
      res.writeHead(200, {'content-type':'text/event-stream'});
      const calls = [
        {id:'workspace-context',name:context,args:{},expect:[project,'local_workspace']},
        {id:'workspace-read',name:read,args:{path:'src/example.zig'},expect:['const answer = 42']},
        {id:'workspace-list',name:list,args:{path:'src'},expect:['example.zig']},
        {id:'workspace-search',name:search,args:{pattern:'from the selected directory'},expect:['from the selected directory']},
        ...(scoped ? [
          {id:'workspace-deny-absolute',name:read,args:{path:join(root,'private.txt')},expect:['PathOutsideWorkspace']},
          {id:'workspace-deny-parent',name:read,args:{path:'../private.txt'},expect:['PathOutsideWorkspace']},
          {id:'workspace-deny-link',name:read,args:{path:'alias'},expect:['WorkspaceSymlinkOrInvalidDirectory']},
        ] : []),
      ];
      for (const pending of calls) {
        const result = body.messages.find((m:any)=>m.role==='tool'&&m.tool_call_id===pending.id);
        if (!result) {
          res.end('data: '+JSON.stringify({choices:[{index:0,delta:{tool_calls:[{index:0,id:pending.id,type:'function',function:{name:pending.name,arguments:JSON.stringify(pending.args)}}]}}]})+'\n\ndata: [DONE]\n\n');
          return;
        }
        assert(!result.content.includes('out-of-scope marker'), 'Outside contents leaked to provider');
        for (const marker of pending.expect) assert(result.content.includes(marker), pending.id+': '+result.content);
        if (pending.id==='workspace-context' && workspaceReadMode!=='local') assert(result.content.includes('no_ready_terminal_in_binding'), result.content);
        workspaceObserved.add(pending.id);
      }
      res.end(frame(workspaceReceipt)+'data: [DONE]\n\n');
      return;
    }
    res.writeHead(200,{'content-type':'text/event-stream'});
    res.end(frame('Fixture title')+'data: [DONE]\n\n');
  } catch (e) { fixtureErrors.push(String(e)); res.end(); }
});
try {
  const data = join(root, 'data'), rpc = join(root, 'rpc'), project = join(root, 'Example');
  for (const path of [data, rpc, project, join(project, 'src'), join(data, 'credentials')]) await mkdir(path, { mode: 0o700 });
  await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(project, 'src', 'example.zig'), 'const answer = 42;\n// from the selected directory\n');
  await writeFile(join(root, 'private.txt'), 'out-of-scope marker');
  await symlink(join(root, 'private.txt'), join(project, 'alias'));
  const port = await new Promise<number>((ok,fail)=>{server.once('error',fail);server.listen(0,'127.0.0.1',()=>ok((server.address() as {port:number}).port));});
  // Controlled loopback provider validates actual local tool receipts.
  await writeFile(join(data, 'config.toml'), '[meta]\nconfig_revision=1\n'+(referenceLight ? '[ui]\ntheme="reference-light"\n' : '')+'[ai]\ndefault_provider="fixture"\n[[ai.providers]]\nid="fixture"\nkind="openai_compat"\nendpoint="http://127.0.0.1:'+port+'/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="fixture"\ncontext_window=200000\ndefault=true\n');
  if (workspaceReadMode === 'kvm') {
    const payload = JSON.stringify({endpoint:{host:'127.0.0.1',https_port:1},username:'fixture',display:{scale:'fit',read_only_requested:true}});
    await writeFile(join(data,'hosts.toml'), `[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="bmc_ikvm"\nname="Isolated KVM workspace fixture"\npayload=${JSON.stringify(payload)}\n`);
  }
  if (workspaceReadMode === 'ssh' || workspaceReadMode === 'sftp' || workspaceReadMode === 'group-sftp') {
    sshPeer = spawn(process.env.ZW_TEST_PYTHON ?? 'python3', ['e2e/ai_remote_picker_peer.py','--out',join(root,'peer')], {stdio:['ignore','ignore','inherit']});
    sshStopped = new Promise(done => sshPeer!.once('close', done));
    let ready: {port:number,known_host:string}|undefined;
    for (let i=0; !ready && sshPeer.exitCode==null && i<300; i++) {
      try { ready = JSON.parse(await readFile(join(root,'peer','ready.json'),'utf8')); }
      catch { await new Promise(done=>setTimeout(done,50)); }
    }
    assert(ready, 'isolated SSH fixture failed to start');
    const configPath = join(data,'config.toml');
    await writeFile(configPath,(await readFile(configPath,'utf8'))+'\n[ssh]\nauto_shell_integration=false\nauto_reconnect=false\n');
    await writeFile(join(data,'known_hosts'),ready.known_host);
    await writeFile(join(data,'hosts.toml'),`[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="${workspaceReadMode==='group-sftp'?'sftp':workspaceReadMode}"\nauth_mode="password"\noptions={strict_host_key=true}\nname="Isolated remote workspace fixture"\nhost="127.0.0.1"\nport=${ready.port}\nuser="fixture"\nauth={password="ai-readonly"}\n`);
  }
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  const h = await import(join(prefix, 'share/zenit/harness/client.ts'));
  child = spawn(join(prefix, 'bin/zerowork'), [], { env: {
    ...process.env, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0',
    ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel',
    OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '', ZDOTDIR: root,
    ZW_TEST_WORKSPACE_PICK_DIRECTORY: project,
  }, stdio: ['ignore', 'ignore', 'pipe'] });
  child.stderr?.on('data', (bytes: Buffer) => { log = (log + String(bytes)).slice(-4500); });
  shutdown = new Promise(done => child!.once('close', done));
  const shown = (n: any) => !n.hidden && n.visible !== false && (n.effective_opacity ?? 1) > 0 && n.rect?.w > 0 && n.rect?.h > 0;
  const visible = (id: string) => h.waitFor(async () => (await h.query(id)).find(shown) ?? null, workspaceReadMode ? 30000 : 12000);
  const flatten = (n: any): any[] => Array.isArray(n) ? n.flatMap(flatten) : n ? [n, ...(n.children ?? []).flatMap(flatten)] : [];
  const content = (n: any) => flatten(n).filter(shown).map(n => n.text || '').join(' ');
  let step = '';
  const click = async (id: string) => {
    step = id;
    const node = await visible(id);
    const located = await h.clickTestId(id);
    assert(located.ok, JSON.stringify(located));
  };
  try {
    await h.waitForServerReady(16000);
    assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), child.pid);
    await h.resizeWindow(referenceLight ? 1440 : 1280, referenceLight ? 900 : 800);
    if (workspaceReadMode) {
        if (workspaceReadMode === 'local') {
          await click('workspace.empty.local');
        } else {
          // Material-only attached SSH: establish a transport, but disable
          // shell integration so it cannot offer trusted command execution.
          if (workspaceReadMode!=='kvm') { await click('workspace.empty.local'); await visible('terminal.surface'); }
          if ((await h.query('sidebar.rail.expand')).some(shown)) await click('sidebar.rail.expand');
          await click('sidebar.host'); await h.key('return');
          step = 'waiting for isolated attached transport: '+workspaceReadMode;
          if (workspaceReadMode==='kvm') await visible('bmc.content');
          else await h.waitFor(async () => {
            const secret = (await h.query('plugin.challenge.secret')).find(shown);
            if (secret) {
              await h.clickAt(secret.rect.x+secret.rect.w/2,secret.rect.y+secret.rect.h/2);
              await h.type_('ai-readonly');
              const submit = (await h.query('plugin.challenge.submit')).find(shown);
              if (submit) await h.clickAt(submit.rect.x+submit.rect.w/2,submit.rect.y+submit.rect.h/2);
            }
            const tabCount = flatten((await h.query('tabs.strip')).find(shown)).filter(n => shown(n) && /^tabs\.tab\.\d+$/.test(n.test_id||'')).length;
            return tabCount === 2 && (await h.query(workspaceReadMode==='sftp' || workspaceReadMode==='group-sftp' ? 'files.workspace' : 'terminal.input')).some(shown) && !(await h.query('connection.progress')).some(shown) || null;
          },30000);
        }
        if (workspaceReadMode==='group-sftp') {
          const tab = await h.waitFor(async()=>flatten((await h.query('tabs.strip')).find(shown))
            .find(n=>shown(n)&&/^tabs\.tab\.\d+$/.test(n.test_id||'')&&content(n).includes('Isolated remote workspace fixture'))??null,15000);
          const point={x:tab.rect.x+tab.rect.w/2,y:tab.rect.y+tab.rect.h/2,button:'right'};
          assert((await h.request('POST','/mouse_down',point)).ok);
          assert((await h.request('POST','/mouse_up',point)).ok);
          await click('context.menu.join_session_group');
          await click('groups.join.name'); assert((await h.type_('SFTP only')).ok);
          await click('groups.join.accept');
          await visible('groups.workspace');
        }
        if (workspaceReadMode==='ssh' || workspaceReadMode==='local') { await visible('terminal.surface'); await click('ai.strip'); }
        else assert((await h.key('j', {cmd:true})).ok);
        await visible('ai.panel');
        await click('ai.composer.attachment');
        await click('ai.attachment.workspace');
      step = 'explicit workspace choice and model-visible file tools';
      await h.waitFor(async()=>content(await h.query('ai.workspace.name')).includes('Example') || null,12000);
      await click('ai.prompt'); assert((await h.type_(workspacePrompt)).ok);
      assert((await h.key('return')).ok);
      await h.waitFor(async()=>content(await h.query('ai.conversation.viewport')).includes(workspaceReceipt) || null,25000);
      assert.deepEqual(fixtureErrors, []);
      assert.equal(workspaceObserved.size, ['sftp','kvm','group-sftp'].includes(workspaceReadMode) ? 7 : 4);
      if (workspaceReadMode === 'ssh') for (const logName of ['opens.jsonl','reads.jsonl']) {
        const logPath=join(root,'peer',logName);
        const observed=await readFile(logPath,'utf8').catch(e=>{if(e.code==='ENOENT') return ''; throw e;});
        assert.equal(observed,'','the Mac local-file request must not issue SSH/SFTP file I/O');
      }
      console.log('PASS workspace mode='+workspaceReadMode+' actual provider receipt for '+[...workspaceObserved].join(', '));
    }
  } catch (e) {
    const tree = await h.tree().catch(() => null);
    const ids = flatten((tree as any)?.root ?? (tree as any)?.tree ?? tree).filter(shown).map(n => n.test_id).filter(Boolean);
    const details = await Promise.all(['ai.workspace.shell','ai.empty.configured','ai.empty.recent','ai.workspace.workspace','ai.sessions','ai.workspace.preview','ai.workspace.files','ai.workspace.file.0','ai.feedback.text','context.menu.join_session_group','groups.workspace','ai.interaction.target','sidebar.host','sidebar.rail.expand','connection.progress','terminal.surface','ai.attachment.workspace'].map(async id => [id,(await h.query(id)).map((n:any) => ({shown:shown(n),text:content(n).slice(0,220)}))]));
    throw new Error(`native step ${step || 'startup'}: ${e}; accepted file requests: ${approved.length}; fixture error: ${fixtureErrors.join("; ")}; sections: ${JSON.stringify(details)}; visible: ${ids.slice(0,90).join(',')}; ${log}`);
  }
} finally {
  if (child && child.exitCode == null && child.signalCode == null) child.kill('SIGTERM');
  if (shutdown) await shutdown;
  if (sshPeer && sshPeer.exitCode==null) sshPeer.kill('SIGTERM');
  if (sshStopped) await sshStopped;
  if (server.listening) {server.closeAllConnections(); await new Promise<void>(resolve => server.close(()=>resolve()));}
  await rm(root, {recursive:true, force:true});
}
