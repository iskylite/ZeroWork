/** Native, background-only acceptance for the standalone AI Files inspector.
 * Build with -Dtest-mode=true. No production provider, SSH, real Keychain, saved user
 * preferences or system-wide UI scripting. Fixtures are removed on exit. */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdir, mkdtemp, readFile, readdir, realpath, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { createServer, type ServerResponse } from 'node:http';
import { join, resolve } from 'node:path';

const diffTrial = process.argv.includes('--workspace-turn-diff');
const previewOnly = process.argv.includes('--file-preview-only');
const workspaceReadMode = process.argv.find(arg => arg.startsWith('--workspace-read='))?.split('=')[1];
assert(!workspaceReadMode || ['standalone','local','ssh','sftp','kvm','group-sftp'].includes(workspaceReadMode));
const workspacePrompt = 'Read and list my explicitly selected Mac project';
const workspaceReceipt = 'MAC_WORKSPACE_READ_CONFIRMED';
const workspaceObserved = new Set<string>();
let sshPeer: ReturnType<typeof spawn> | undefined;
let sshStopped: Promise<unknown> | undefined;

const layoutOnly = process.argv.includes('--layout-only');
const referenceLight = process.argv.includes('--reference-light');
const layoutPrompt = '你可以读取到我的笔记吗？可以的话读取下山东历城项目的记录';
const diffPrompt = 'Write an isolated verification marker';
const nextPrompt = 'Explain the last status without doing any work';
const diffBody = 'verified file change from this turn\n';
let diffWrites = 0;
const referenceSwitch = process.argv.includes('--workspace-reference-switch');
const referenceTrial = referenceSwitch || process.argv.includes('--workspace-reference');
const originalText = 'Original preview sentence.\nUTF-8: 已经预览。\n';
const changedText = 'Latest preview sentence.\nUTF-8: 发这个版本。\n';
const approved: string[] = [];
let failTrial = false;

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-inspector-')));
let child: ReturnType<typeof spawn> | undefined;
let shutdown: Promise<unknown> | undefined;
let log = '';
const holds = new Map<string, ServerResponse>();
const prompts: Record<string,string> = { A: 'private prompt for page Alpha', B: 'private prompt for page Beta' };
const imageFixture = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAYAAACIhL/AAAAAN0lEQVR4nO3OMREAIAAAIbtYyPTW0RTeOzCwM/Zc52ejDggK1gFBwTogKFgHBAXrgKBgHRB87QJEpo55DU5mIwAAAABJRU5ErkJggg==', 'base64');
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
    if (layoutOnly && lastUser === layoutPrompt) {
      assert.equal(req.headers.authorization, undefined);
      res.writeHead(200, {'content-type': 'text/event-stream'});
      res.end(frame('LAYOUT_FIXTURE_OK')+'data: [DONE]\n\n');
      return;
    }
    if (workspaceReadMode && user.some((item:any) => item.content === workspacePrompt) && body.tools?.length) {
      const project = join(root, 'Example');
      const scoped = ['standalone','sftp','kvm','group-sftp'].includes(workspaceReadMode);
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
    if (diffTrial && body.tools?.length) {
      const prompt = user.findLast((item:any) => [diffPrompt, nextPrompt].includes(item.content))?.content;
      res.writeHead(200, {'content-type': 'text/event-stream'});
      if (prompt === nextPrompt) { res.end(frame('WORKSPACE_DIFF_NEXT')+'data: [DONE]\n\n'); return; }
      assert.equal(prompt, diffPrompt);
      const writeTool = 'host__local_uwrite_utext';
      assert(body.tools.some((item:any) => item.function.name === writeTool), 'group must advertise authorized Local workspace write');
      const result = body.messages.find((message:any) => message.role === 'tool' && message.tool_call_id === 'diff-real-write');
      if (result) {
        const wireResult = JSON.parse(result.content);
        assert.equal(wireResult.status, 'succeeded');
        assert(result.content.includes('managed_local_file_tools'));
        diffWrites += 1;
        res.end(frame('WORKSPACE_DIFF_COMPLETE')+'data: [DONE]\n\n');
        return;
      }
      res.end('data: '+JSON.stringify({choices:[{index:0,delta:{tool_calls:[{index:0,id:'diff-real-write',type:'function',function:{name:writeTool,arguments:JSON.stringify({path:'src/created.txt',mode:'create',text:diffBody,request_key:'diff-real-write'})}}]}}]})+'\n\ndata: [DONE]\n\n');
      return;
    }
    if (referenceTrial && typeof lastUser === 'string' && lastUser.includes('<workspace_text_attachment>')) {
      assert.equal(req.headers.authorization, undefined, 'the file trial cannot use a model credential');
      assert.equal((body.tools || []).length, 0, 'the file trial cannot offer agent tools');
      assert(!wire.includes(root), 'the model must not receive the absolute workspace path');
      const match = lastUser.match(/<workspace_text_attachment>\nrelative_path="src\/guide.txt"\nbytes=(\d+)\ntext:\n([\s\S]*)\n<\/workspace_text_attachment>$/);
      assert(match, 'expected one exact file attachment body');
      assert.equal(Buffer.byteLength(match[2]), Number(match[1]));
      approved.push(match[2]);
      if (failTrial) { res.writeHead(429, {'retry-after':'0'}); res.end('synthetic limit'); return; }
      res.writeHead(200, {'content-type':'text/event-stream'});
      res.end(frame('WORKSPACE_TRIAL_COMPLETE')+'data: [DONE]\n\n');
      return;
    }
    assert(!wire.includes(originalText) && !wire.includes(changedText), 'raw text leaked outside its bounded provider request');
    const matched = Object.keys(prompts).filter(k => wire.includes(prompts[k]));
    res.writeHead(200,{'content-type':'text/event-stream'});
    if (!body.tools?.length && (!matched.length || holds.has(matched[0]))) {res.end(frame('Fixture title')+'data: [DONE]\n\n');return;}
    if (matched.length !== 1 || holds.has(matched[0])) {throw new Error('duplicate or cross-page model request: '+JSON.stringify(matched));}
    const key = matched[0]; holds.set(key, res); res.write(frame(key+'_STREAM_START'));
  } catch (e) { fixtureErrors.push(String(e)); res.end(); }
});
try {
  const data = join(root, 'data'), rpc = join(root, 'rpc'), project = join(root, 'Example');
  for (const path of [data, rpc, project, join(project, 'src'), join(data, 'credentials')]) await mkdir(path, { mode: 0o700 });
  await writeFile(join(data, 'credentials', '.local-storage'), '1', { mode: 0o600 });
  await writeFile(join(project, 'src', 'example.zig'), 'const answer = 42;\n// from the selected directory\n');
  if (referenceTrial) await writeFile(join(project, 'src', 'guide.txt'), originalText);
  await writeFile(join(root, 'private.txt'), 'out-of-scope marker');
  await symlink(join(root, 'private.txt'), join(project, 'alias'));
  // Restore one explicitly selected workspace on the first tab. A second
  // freshly created AI tab must not inherit the root or rendered source.
  const port = await new Promise<number>((ok,fail)=>{server.once('error',fail);server.listen(0,'127.0.0.1',()=>ok((server.address() as {port:number}).port));});
  // The only model is a controlled loopback fixture. It holds two responses
  // open together; distinct prompts and response markers verify real routing.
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
  const identity = await stat(project), agent = randomBytes(16).toString('hex'), conversation = randomBytes(16).toString('hex');
  const baseline = [
    { schema: 1, event: { kind: 'create', conversation, agent, owner: diffTrial ? {group:1} : { session: 1 }, revision: 2 } },
    { schema: 4, event: { kind: 'workspace_update', conversation, agent, revision: 2,
      workspace: { revision: 2, availability: 'ready', directory: project, resolved_directory: project, directory_identity: { device: identity.dev, inode: identity.ino } },
      workspace_change: { before_revision: 1, reason: 'set' } } },
    { schema: 1, event: { kind: 'checkpoint', conversation, agent, revision: 2, turn: 1 }, messages: [{ role: 'user', content: 'fixture' }] },
  ];
  if (!previewOnly && !workspaceReadMode) await writeFile(join(data, 'ai-sessions.jsonl'), baseline.map(v => JSON.stringify(v)).join('\n') + '\n', {mode: 0o600});
  process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
  const h = await import(join(prefix, 'share/zenit/harness/client.ts'));
  const trialEndpoint = referenceTrial ? 'http://127.0.0.1:'+port+'/v1/chat/completions' : '';
  child = spawn(join(prefix, 'bin/zerowork'), [], { env: {
    ...process.env, ZEROWORK_DATA_DIR: data, ZEROWORK_AUTOCONNECT: '0',
    ZENIT_E2E_BACKGROUND: '1', ZENIT_E2E_ISOLATE_POINTER: '1', ZW_TEST_CREDENTIAL_RESPONSE: 'cancel',
    OPENAI_API_KEY: '', ANTHROPIC_API_KEY: '', ZDOTDIR: root,
    ...(previewOnly || workspaceReadMode ? { ZW_TEST_WORKSPACE_PICK_DIRECTORY: project } : {}),
    ...(referenceTrial ? { ZW_TEST_WORKSPACE_FILE_ENDPOINT: trialEndpoint } : {}),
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
    const located = referenceTrial && id.startsWith('ai.workspace.file.')
      ? await h.clickAt(node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2)
      : await h.clickTestId(id);
    assert(located.ok, JSON.stringify(located));
  };
  try {
    await h.waitForServerReady(16000);
    assert.equal(Number(JSON.parse(await readFile(join(rpc, 'owner.json'), 'utf8')).pid), child.pid);
    await h.resizeWindow(diffTrial ? 1660 : referenceLight ? 1440 : 1280, diffTrial ? 1000 : referenceLight ? 900 : 800);
    if (workspaceReadMode) {
      if (workspaceReadMode === 'standalone') {
        await click('toolbar.new_session'); await click('session.menu.ai');
        await visible('ai.workspace.shell');
        await click('ai.workspace.workspace');
      } else {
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
      }
      step = 'explicit workspace choice and model-visible file tools';
      await h.waitFor(async()=>content(await h.query('ai.workspace.name')).includes('Example') || content(await h.query('ai.workspace.workspace')).includes('Example') || null,12000);
      await click('ai.prompt'); assert((await h.type_(workspacePrompt)).ok);
      assert((await h.key('return')).ok);
      await h.waitFor(async()=>content(await h.query('ai.conversation.viewport')).includes(workspaceReceipt) || null,25000);
      assert.deepEqual(fixtureErrors, []);
      assert.equal(workspaceObserved.size, ['standalone','sftp','kvm','group-sftp'].includes(workspaceReadMode) ? 7 : 4);
      if (workspaceReadMode === 'ssh') for (const logName of ['opens.jsonl','reads.jsonl']) {
        const logPath=join(root,'peer',logName);
        const observed=await readFile(logPath,'utf8').catch(e=>{if(e.code==='ENOENT') return ''; throw e;});
        assert.equal(observed,'','the Mac local-file request must not issue SSH/SFTP file I/O');
      }
      console.log('PASS workspace mode='+workspaceReadMode+' actual provider receipt for '+[...workspaceObserved].join(', '));
    } else if (diffTrial) {
      await click('workspace.empty.local');
      await visible('terminal.surface');
      const chooseContext = async (node:any) => {
        const point = {x:node.rect.x+node.rect.w/2, y:node.rect.y+node.rect.h/2, button:'right'};
        assert((await h.request('POST','/mouse_down',point)).ok);
        assert((await h.request('POST','/mouse_up',point)).ok);
      };
      const localTab = flatten((await h.query('tabs.strip')).find(shown)).find(n=>shown(n)&&/^tabs\.tab\.\d+$/.test(n.test_id||''));
      assert(localTab);
      await click(localTab.test_id);
      await chooseContext(await visible(localTab.test_id));
      await click('context.menu.join_session_group');
      await click('groups.join.name'); assert((await h.type_('Diff test group')).ok);
      await click('groups.join.accept');
      await click('groups.tab');
      await visible('groups.workspace');
      await h.key('j', { cmd: true }); await visible('ai.panel');
      await click('ai.sessions');
      await click('ai.session.restore.2');
      step = 'restored group data authority';
      await h.waitFor(async () => content(await h.query('ai.workspace.name')).includes('Example') || null, 16000);
      await click('toolbar.new_session');
      await click('session.menu.ai');
      await visible('ai.workspace.shell');
      const aiTab = await h.waitFor(async () => flatten((await h.query('tabs.strip')).find(shown))
        .find(n=>shown(n) && /^tabs\.tab\.\d+$/.test(n.test_id||'') && content(n).includes('AI Agent')) ?? null, 12000);
      await chooseContext(aiTab);
      await click('context.menu.join_session_group');
      await click('groups.join.existing');
      await click('groups.tab');
      await visible('ai.workspace.shell');
      step = 'actual group AI workspace binding';
      await h.waitFor(async () => content(await h.query('ai.workspace.workspace')).includes('Example') || null, 16000);
      const submitDiff = async (prompt:string) => {
        await click('ai.prompt');
        assert((await h.type_(prompt)).ok);
        assert((await h.key('return')).ok);
      };
      await submitDiff(diffPrompt);
      step = 'explicit actual managed write approval';
      await h.waitFor(async () => content(await h.query('ai.interaction.target')).includes(join(project, 'src', 'created.txt')) || null, 18000);
      await assert.rejects(stat(join(project, 'src', 'created.txt')), {code:'ENOENT'});
      await click('ai.interaction.approve');
      step = 'actual write confirmed with real provider tool receipt';
      await h.waitFor(async () => content(await h.query('ai.workspace.shell')).includes('WORKSPACE_DIFF_COMPLETE') && diffWrites === 1 || null, 18000);
      assert.equal(await readFile(join(project,'src','created.txt'),'utf8'), diffBody);
      assert(!(await h.query('ai.workspace.preview.diff')).some(shown), 'Diff requires an active text preview');
      if (!(await h.query('ai.workspace.inspector')).some(shown)) await click('ai.workspace.inspector.toggle');
      await click('ai.workspace.files.refresh');
      await click('ai.workspace.file.0');
      step = 'new managed file visible';
      await h.waitFor(async () => content(await h.query('ai.workspace.files')).includes('created.txt') || null, 12000);
      await click('ai.workspace.file.1');
      step = 'source text still shown before choosing Diff';
      await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes(diffBody.trimEnd()) || null, 12000);
      assert(!content(await h.query('ai.workspace.preview')).includes('+1'));
      await click('ai.workspace.preview.diff');
      step = 'verified one-operation Diff visible';
      await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('+1 '+diffBody.trimEnd()) || null, 12000);
      assert(content(await h.query('ai.workspace.preview.diff.status')).includes('不代表整个回合'));
      await click('ai.workspace.preview.source');
      await click('ai.workspace.file.2');
      step = 'another file remains source';
      await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('const answer = 42') || null, 12000);
      await click('ai.workspace.preview.diff');
      await h.waitFor(async () => content(await h.query('ai.workspace.preview.diff.status')).includes('已保留源码') || null, 12000);
      assert(content(await h.query('ai.workspace.preview')).includes('const answer = 42'));
      assert(!content(await h.query('ai.workspace.preview')).includes(diffBody.trimEnd()));
      await click('ai.workspace.inspector.close');
      await submitDiff(nextPrompt);
      step = 'older receipt is not reachable from the new visible turn';
      await h.waitFor(async () => content(await h.query('ai.workspace.shell')).includes('WORKSPACE_DIFF_NEXT') || null, 15000);
      await click('ai.workspace.inspector.toggle');
      await visible('ai.workspace.preview');
      assert(!(await h.query('ai.workspace.preview.diff')).some(shown));
      assert(content(await h.query('ai.workspace.preview')).includes('const answer = 42'));
      assert.deepEqual(fixtureErrors, []);
      assert(!/keychain-access|keychain prompt/i.test(log));
      console.log('PASS: authorized real managed write → current visible group AI turn → verified single-operation Diff; different file keeps source; next turn revokes access; isolated Local credentials.');
    } else {
    await click('toolbar.new_session');
    await click('session.menu.ai');
    await visible('ai.workspace.shell');
    step = 'standalone chrome, conversation rail and inspector geometry';
    const x = (n: any) => n.rect.x;
    const trailing = (n: any) => n.rect.x + n.rect.w;
    const center = await visible('ai.workspace.center');
    const capsule = await visible('workspace.tabs.capsule');
    assert(x(capsule) >= 96 && x(capsule) < x(center), 'tab capsule must respect only the native window chrome');
    const sameCapsule = async () => {
      const current = (await visible('workspace.tabs.capsule')).rect;
      for (const axis of ['x', 'y', 'w', 'h']) assert(Math.abs(current[axis] - capsule.rect[axis]) < 0.75, 'AI rails moved the window tab capsule: ' + axis);
    };
    assert(trailing(await visible('ai.workspace.left')) < x(center), 'conversation rail uses the workspace gutter');
    await click('ai.workspace.collapse');
    await h.waitFor(async () => x(await visible('ai.workspace.center')) < x(center) - 100 || null);
    await sameCapsule();
    await click('ai.workspace.expand');
    await sameCapsule();
    await click('ai.workspace.inspector.toggle');
    const rail = await visible('ai.workspace.inspector'), tabs = await visible('ai.workspace.inspector.tabs');
    step = 'inspector mouse, keyboard and layout bounds';
    const resizeId = 'ai.workspace.inspector.resize';
    const railWidth = (expected: number) => h.waitFor(async () => {
      const current = await visible('ai.workspace.inspector');
      return Math.abs(current.rect.w - expected) < 1 ? current : null;
    }, 5000);
    const dragInspector = async (delta: number) => {
      const { rect } = await visible(resizeId);
      const pt = { x: rect.x + rect.w / 2, y: rect.y + rect.h / 2 };
      assert((await h.mouseDown(pt.x, pt.y)).ok);
      assert((await h.mouseMove(pt.x + Math.sign(delta) * 4, pt.y)).ok);
      assert((await h.mouseMove(pt.x + delta, pt.y)).ok);
      assert((await h.mouseUp(pt.x + delta, pt.y)).ok);
    };
    const separator = await visible(resizeId);
    assert(Math.abs(x(separator) - trailing(await visible('ai.workspace.center'))) < 1 && Math.abs(trailing(separator) - x(rail)) < 1, 'resizer must occupy the existing gutter');
    await dragInspector(-72);
    assert(Math.abs(trailing(await railWidth(rail.rect.w + 72)) - trailing(rail)) < 1, 'inspector right edge must stay anchored');
    await click(resizeId);
    assert.equal((await h.focused()).test_id, resizeId);
    assert((await h.key('left')).ok);
    await railWidth(rail.rect.w + 88);
    assert((await h.key('home')).ok);
    await railWidth(280);
    const maximum = Math.min(640, (await visible('ai.workspace.shell')).rect.w - (await visible('ai.workspace.left')).rect.w - 24 - 360);
    assert((await h.key('end')).ok);
    await railWidth(maximum);
    assert((await visible('ai.workspace.center')).rect.w >= 359, 'inspector resize must leave usable conversation width');
    await sameCapsule();
    await dragInspector(maximum - rail.rect.w);
    await railWidth(rail.rect.w);
    assert(x(tabs) > x(rail) && trailing(tabs) < trailing(rail), 'tabs fit inside inspection pane');
    for (const tab of ['files', 'members', 'board', 'graph', 'rounds']) {
      const node = await visible('ai.workspace.inspector.tab.' + tab);
      assert(x(node) >= x(tabs) && trailing(node) <= trailing(tabs) + 1 && node.rect.w >= 35 && node.rect.h >= 24);
      await click(node.test_id);
    }
    await click('ai.workspace.inspector.tab.files');
    await click('ai.workspace.inspector.close');
    if (layoutOnly) {
      step = 'first user bubble in a fresh standalone conversation';
      await click('ai.prompt');
      assert((await h.type_(layoutPrompt)).ok);
      assert((await h.key('return')).ok);
      await h.waitFor(async () => content(await h.query('ai.workspace.shell')).includes('LAYOUT_FIXTURE_OK') || null, 10000);
      const viewport = await visible('ai.conversation.viewport');
      const firstBubble = await visible('ai.message.user.bubble');
      assert(content(firstBubble).includes(layoutPrompt));
      assert(firstBubble.rect.y - viewport.rect.y >= 17, 'first message must not touch the transcript top edge');
      const bubbleFitsConversation = async () => h.waitFor(async () => {
        const bubble = await visible('ai.message.user.bubble');
        const row = await visible('ai.message.user.row');
        return bubble.rect.w >= Math.min(300, row.rect.w * 0.65) &&
          bubble.rect.w <= row.rect.w * 0.75 + 1 &&
          Math.abs(trailing(bubble) - trailing(row)) < 1 ? bubble.rect : null;
      }, 5000);
      await bubbleFitsConversation();
      await click('ai.workspace.inspector.toggle');
      await railWidth(rail.rect.w);
      await sameCapsule();
      await bubbleFitsConversation();
      if (process.env.ZW_AI_INSPECTOR_CAPTURE) {
        await h.mouseMove(2, 2);
        assert((await h.screenshot(resolve(process.env.ZW_AI_INSPECTOR_CAPTURE))).ok, 'could not capture layout');
      }
      await h.resizeWindow(860, 480);
      await railWidth(rail.rect.w);
      await h.waitFor(async () => !(await h.query('ai.workspace.left')).some(shown) ? true : null);
      assert((await visible('ai.workspace.center')).rect.w >= 359, 'compact layout retains the conversation');
      await bubbleFitsConversation();
      await visible('ai.prompt');
      assert.deepEqual(fixtureErrors, []);
      assert(!/keychain-access|keychain prompt/i.test(log));
      console.log(`PASS: standalone tab stable through rails; inspector mouse and keyboard ${280}–${maximum}pt; new first message top inset ${firstBubble.rect.y - viewport.rect.y}pt.`);
    } else {
    assert(!(await h.query('ai.workspace.file.0')).some(shown), 'historical root must not leak into new conversation');
    if (previewOnly) {
      await click('ai.workspace.workspace');
      step = 'live workspace binding through the test-mode folder chooser';
      await h.waitFor(async () => content(await h.query('ai.workspace.workspace')).includes('Example') || null, 12000);
      await visible('ai.workspace.file.0');
    } else {
    await click('ai.workspace.history');
    // The welcome view has a second Restore action for the same conversation.
    // Click the opened history menu's button, not the welcome action behind it.
    step = 'restore fixture from the history menu';
    const restore = await h.waitFor(async () => (await h.query('ai.sessions.menu')).filter(shown).flatMap(flatten)
      .find((n:any) => n.test_id === 'ai.session.restore.2' && shown(n)) ?? null, 12000);
    assert((await h.clickAt(restore.rect.x + restore.rect.w / 2, restore.rect.y + restore.rect.h / 2)).ok);
    assert(content(await visible('ai.history.resumed')).includes('以上是旧会话记录'), 'history boundary must keep its visible meaning');
    step = 'first message has scrollable top inset';
    const viewport = await visible('ai.conversation.viewport');
    const firstBubble = await visible('ai.message.user.bubble');
    assert(firstBubble.rect.y - viewport.rect.y >= 17, 'first message must not touch the transcript top edge');
    }
    await click('ai.workspace.file.0'); // src (directory)
    if (referenceTrial) {
      const previewText = async (label: string) => {
        await visible('ai.workspace.file.0');
        if (!content(await h.query('ai.workspace.files')).includes('guide.txt')) await click('ai.workspace.file.0');
        await h.waitFor(async () => content(await h.query('ai.workspace.files')).includes('guide.txt') || null, 12000);
        await click('ai.workspace.file.2');
        step = 'preview exact text: ' + label;
        await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes(label) || null, 10000);
        await visible('ai.workspace.preview.insert');
      };
      const attach = async () => {
        await click('ai.workspace.preview.insert');
        step = 'confirmation adds path only';
        await h.waitFor(async () => (await h.inputState('ai.prompt')).buffer === '@file: src/guide.txt' || null, 10000);
      };
      const rejected = async () => await h.waitFor(async () => content(await h.query('ai.feedback.text')).includes('请重新预览并引用') || null, 16000);
      const pressSend = async () => assert((await h.key('return')).ok);
      await previewText('Original preview sentence.');
      await attach();
      assert.deepEqual(approved, [], 'preview and attaching a draft must not send bytes');
      await writeFile(join(project, 'src', 'guide.txt'), changedText);
      step = 'changed between preview and Send';
      await pressSend();
      await rejected();
      assert.deepEqual(approved, []);
      await previewText('Latest preview sentence.');
      await attach();
      step = 'send fresh selection';
      await pressSend();
      await h.waitFor(async () => content(await h.query('ai.workspace.shell')).includes('WORKSPACE_TRIAL_COMPLETE') || null, 16000);
      assert.deepEqual(approved, [changedText]);

      if (referenceSwitch) {
        // A second tentative draft is revoked by leaving the bound AI surface.
        await previewText('Latest preview sentence.');
        await attach();
        await click('toolbar.new_session');
        await click('session.menu.ai');
        const tabs = flatten((await h.query('tabs.strip')).find(shown)).filter(n=>/^tabs\.tab\.\d+$/.test(n.test_id||'')).sort((x,y)=>x.rect.x-y.rect.x);
        assert.equal(tabs.length, 2);
        await click(tabs[0].test_id);
        step = 'restored UI draft does not retain file permission';
        await click('ai.prompt');
        await h.waitFor(async () => (await h.inputState('ai.prompt')).buffer === '@file: src/guide.txt' || null, 10000);
        await pressSend();
        await rejected();
        assert.deepEqual(approved, [changedText]);

      } else {
        // A retryable network result must not replay an authorized file body.
        await previewText('Latest preview sentence.');
        await attach();
        step = 'provider 429 must not replay the file';
        failTrial = true;
        await pressSend();
        await h.waitFor(() => approved.length === 2 || null, 16000);
        await rejected();
        await new Promise(resolve => setTimeout(resolve, 1500));
        assert.deepEqual(approved, [changedText, changedText]);

      }

      for (const entry of await readdir(data)) {
        if (!/^ai-sessions.*\.jsonl$/.test(entry)) continue;
        const journal = await readFile(join(data, entry), 'utf8');
        assert(!journal.includes('Original preview sentence.') && !journal.includes('Latest preview sentence.'), 'implicit journal must not contain file text');
        assert(!journal.includes('<workspace_text_attachment>'), 'provider-only content leaked to disk');
      }
      assert.deepEqual(fixtureErrors, []);
      assert(!/keychain-access|keychain prompt/i.test(log));
      console.log('PASS: real app previews and adds only a draft reference; changed file rejects; new selection sends exact UTF-8 once; no journal attachment body.');
      console.log(referenceSwitch ? 'PASS: leaving/reopening the originating AI tab does not restore the draft permission.' : 'PASS: retryable model result does not resend the attachment body.');
    } else {
    step = 'expanded source'; await h.waitFor(async () => content(await h.query('ai.workspace.files')).includes('example.zig') || null, 12000);
    await click('ai.workspace.file.1');
    step = 'disk text'; await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('const answer = 42') || null, 12000);
    step = 'refresh the list without blanking the preview';
    await click('ai.workspace.files.refresh');
    await h.waitFor(async () => !(await h.query('ai.workspace.files.status')).some(shown) || null, 12000);
    assert(content(await h.query('ai.workspace.preview')).includes('const answer = 42'));
    step = 'refresh the selected file from disk';
    const sourcePath = join(project, 'src', 'example.zig');
    const initialSource = await readFile(sourcePath);
    await writeFile(sourcePath, 'const answer = 73;\n');
    await click('ai.workspace.preview.refresh');
    await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('const answer = 73') || null, 12000);
    step = 'keep the previous preview when a refresh fails';
    await writeFile(sourcePath, Buffer.from([0x00, 0x01, 0x02]));
    await click('ai.workspace.preview.refresh');
    await h.waitFor(async () => content(await h.query('ai.workspace.preview.status')).includes('已保留上次预览') || null, 12000);
    assert(content(await h.query('ai.workspace.preview')).includes('const answer = 73'));
    await writeFile(sourcePath, initialSource);
    step = 'resize and close the preview without closing the file list';
    const beforePreview = await visible('ai.workspace.preview');
    const grip = await visible('ai.workspace.preview.resize');
    const gripX = grip.rect.x + grip.rect.w / 2, gripY = grip.rect.y + grip.rect.h / 2;
    assert((await h.mouseMove(gripX, gripY)).ok);
    assert((await h.mouseDown(gripX, gripY)).ok);
    assert((await h.mouseMove(gripX, gripY - 70)).ok);
    assert((await h.mouseUp(gripX, gripY - 70)).ok);
    await h.waitFor(async () => (await visible('ai.workspace.preview')).rect.h > beforePreview.rect.h + 40 || null, 5000);
    await click('ai.workspace.preview.close');
    assert(!(await h.query('ai.workspace.preview')).some(shown));
    await visible('ai.workspace.file.1');
    await click('ai.workspace.file.1');
    await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('const answer = 42') || null, 12000);
    if (process.env.ZW_AI_INSPECTOR_CAPTURE) {
      await h.mouseMove(2, 2);
      assert((await h.screenshot(resolve(process.env.ZW_AI_INSPECTOR_CAPTURE))).ok, 'could not capture standalone inspector');
    }
    await click('ai.workspace.file.2'); // alias (symlink)
    step = 'symlink refusal'; await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('不打开符号链接') || null, 12000);
    assert(!content(await h.query('ai.workspace.preview')).includes('out-of-scope marker'));
    await writeFile(join(project, 'src', 'preview-fixture.png'), imageFixture);
    await click('ai.workspace.files.refresh');
    step = 'fresh image row'; await h.waitFor(async () => content(await h.query('ai.workspace.files')).includes('preview-fixture.png') || null, 12000);
    await click('ai.workspace.file.2');
    step = 'native image preview';
    await h.waitFor(async () => (await h.query('ai.workspace.preview.image')).some(n => shown(n) && Math.abs(n.rect.w - 40) < 1 && Math.abs(n.rect.h - 24) < 1) || null, 12000);
    assert(!(await h.query('ai.image')).some(shown), 'preview must not make an attachment');
    await click('ai.workspace.file.1');
    step = 'return from raster to text';
    await h.waitFor(async () => content(await h.query('ai.workspace.preview')).includes('const answer = 42') || null, 12000);
    assert(!(await h.query('ai.workspace.preview.image')).some(shown), 'replacing the preview must remove the raster');
    await click('ai.workspace.file.2'); await visible('ai.workspace.preview.image');
    await click('ai.workspace.inspector.close');
    await h.waitFor(async () => !(await h.query('ai.workspace.inspector')).some(shown) || null, 12000);
    await click('toolbar.new_session'); await click('session.menu.ai');
    await visible('ai.workspace.shell');
    step = 'second tab isolation'; await h.waitFor(async () => !(await h.query('ai.workspace.file.0')).some(shown) || null, 12000);
    assert(!content(await h.query('ai.workspace.shell')).includes('const answer = 42'));
    assert(!(await h.query('ai.workspace.preview.image')).some(shown), 'a second tab must not inherit the raster');
    if (previewOnly) {
      assert.deepEqual(fixtureErrors, []);
      assert(!/keychain-access|keychain prompt/i.test(log), 'unexpected credential use');
      console.log('PASS: native file preview reads the actual selected workspace; tree refresh preserves content, file refresh re-reads disk, failed refresh preserves content, top grip resizes, close/reopen works; symlink and second-tab isolation enforced.');
    } else {
    const tabs = flatten((await h.query('tabs.strip')).find(shown)).filter(n=>/^tabs\.tab\.\d+$/.test(n.test_id||'')).sort((x,y)=>x.rect.x-y.rect.x);
    assert.equal(tabs.length, 2);
    const send = async (key:string) => {
      await click('ai.prompt'); assert((await h.type_(prompts[key])).ok);
      await h.waitFor(async()=>(await h.inputState('ai.prompt')).buffer === prompts[key] || null,5000);
      step = 'send '+key; assert((await h.key('return')).ok);
      step = 'waiting on loopback request '+key;
      await h.waitFor(()=>holds.has(key) || null,16000);
    };
    await click(tabs[0].test_id);
    step = 'explicitly closed inspector stays closed on return';
    await h.waitFor(async () => content(await h.query('ai.workspace.workspace')).includes('Example') || null, 12000);
    assert(!(await h.query('ai.workspace.inspector')).some(shown), 'returning to the same workspace reopened a manually closed inspector');
    await send('A');
    await click(tabs[1].test_id); await send('B');
    assert(!holds.get('A')!.writableEnded && !holds.get('A')!.destroyed, 'A was canceled by switching tabs');
    for(const key of ['B','A']) holds.get(key)!.end(frame(key+'_ONLY_COMPLETE')+'data: [DONE]\n\n');
    for(const [index,id] of [[1,'B'],[0,'A']] as const) {
      await click(tabs[index].test_id);
      step = 'awaiting terminal response '+id;
      const actual = await h.waitFor(async()=>{const text=content(await h.query('ai.workspace.shell')); return text.includes(id+'_ONLY_COMPLETE') ? text : null;},15000);
      assert(!actual.includes((id==='A'?'B':'A')+'_ONLY_COMPLETE'), 'foreign response rendered');
    }
    assert.deepEqual(fixtureErrors,[]);
    console.log('PASS: authorized PNG renders at its natural aspect; a new file and tab clear it; no image or path enters the model request.');
    console.log('PASS: two independent real app tabs have overlapping loopback provider requests; reversed completion stays in its originating tab.');

    // The standalone history button is not a path out of a group's scope.
    const first = await visible(tabs[0].test_id);
    const point = {x:first.rect.x+10, y:first.rect.y+first.rect.h/2, button:'right'};
    await h.request('POST','/mouse_down',point); await h.request('POST','/mouse_up',point);
    await click('context.menu.join_session_group');
    await click('groups.join.name'); assert((await h.type_('Preview scope fixture')).ok);
    await click('groups.join.accept');
    await click('groups.tab');
    step = 'group history restriction';
    await h.waitFor(async () => content(await h.query('ai.workspace.shell')).includes('会话组 AI') || null, 12000);
    assert(!(await h.query('ai.workspace.history')).some(shown), 'global history must not be visible inside the group');
    console.log('PASS: the same AI tab moved into a real group no longer exposes global history.');

    assert(!/keychain-access|keychain prompt/i.test(log), 'unexpected credential use');
    console.log('PASS: actual app menu → standalone AI → directory → disk text; symlink refused, second tab isolated; local-only credentials.');
    }
    }
    }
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
