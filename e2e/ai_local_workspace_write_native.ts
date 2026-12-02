/** Isolated native acceptance for Mac file mutation; no real model, workspace,
 * SSH account, or Keychain. In-repo invocation:
 *   node e2e/ai_local_workspace_write_native.ts standalone|local|ssh
 * ZW_AI_TEST_PREFIX points to a -Dtest-mode=true install; SSH requires
 * Paramiko (ZW_TEST_PYTHON) and only opens a loopback connection. */
import assert from 'node:assert/strict';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdir, mkdtemp, readFile, realpath, rename, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer, type ServerResponse } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const surface = process.argv[2];
assert(['standalone','local','ssh'].includes(surface), 'Choose standalone, local or ssh');
const noteWritable = process.argv.includes('--note-writable');
const part = process.argv.find(arg=>arg.startsWith('--part='))?.slice('--part='.length);
if (!noteWritable && !part) {
  // Each set has its own application profile and real conversation. Limit
  // transcript length so a far-off reply cannot make a filesystem check race.
  let failed = false;
  for (const which of ['permission','paths','scope','organize']) {
    const child = spawn(process.execPath,[process.argv[1],surface,'--part='+which],{stdio:'inherit'});
    const code = await new Promise(resolve=>child.once('exit',resolve));
    if (code!==0) failed = true;
  }
  process.exit(failed ? 1 : 0);
}
assert(noteWritable || ['permission','paths','scope','organize'].includes(part??''));
assert(!noteWritable || surface==='standalone');
const repo = resolve(process.env.ZW_TEST_REPO ?? '.');
const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const binary = join(prefix, 'bin/zerowork');
assert((await readFile(binary)).includes('MENU_BAR_BADGE'), 'Use a test-mode binary');
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-inspector-')));
const data = join(root, 'data'), rpc = join(root, 'rpc'), project = join(root, 'Example'), former = join(root, 'Former');
const external = join(root,'outside'), sentinel = join(external,'marker.txt');
const library = '11111111111111111111111111111111';
const lib = join(data,'notes/libraries',library);
const initial = 'fixture original bytes\n', outside = 'OUTSIDE_SENTINEL_NEVER_IN_MODEL\n';
const payload = 'LOCAL_WRITE_SENTINEL_NEVER_IN_SSH\n';
const appended = 'SCOPED_APPEND\n';
const observed: Record<string, any> = {};
const executions: string[] = [];
const writeTool = 'host.local_write_text', readTool = 'host.local_read_text';
const wire = (s: string) => s.replaceAll('_', '_u').replaceAll('.', '__');
const start = 'WORKSPACE WRITE TEST ', complete = 'WORKSPACE_WRITE_DONE_';
let fixtureError: unknown, step = 'start', log = '';
let formerReference: {file_ref:string, expected_version:string}|undefined;
const done = 'data: [DONE]\n\n';
const sse = (delta: object, reason: string) =>
  'data: ' + JSON.stringify({choices:[{index:0,delta,finish_reason:reason}]}) + '\n\n' + done;
function sendTool(res: ServerResponse, id: string, name: string, args: object) {
  res.end(sse({tool_calls:[{index:0,id,type:'function',function:{name:wire(name),arguments:JSON.stringify(args)}}]}, 'tool_calls'));
}
const create = (id: string, path: string, extra: object = {}) => ({request_key:id,path,mode:'create',text:payload,...extra});
function structured(receipt: any) {
  for (const block of receipt.content ?? []) {
    try { return JSON.parse(block.text); } catch {}
  }
  return receipt;
}
function verifyResult(id: string, receipt: any, expectation: 'succeeded'|'not-written', code?: RegExp) {
  const info = structured(receipt);
  if (expectation === 'succeeded') {
    assert.equal(receipt.status, 'succeeded', JSON.stringify(receipt));
    assert(JSON.stringify(info).includes('managed_local_file_tools'), JSON.stringify(info));
  } else {
    assert.notEqual(receipt.status,'succeeded',JSON.stringify(receipt));
    assert.equal(info.side_effect_started ?? receipt.receipt?.side_effect_started ?? false,false,JSON.stringify(receipt));
    if (code) assert.match(JSON.stringify(receipt),code,id);
  }
  observed[id] = {status:receipt.status, code:info.error_code ?? receipt.receipt?.code ?? null};
}
const server = createServer(async (req, res) => {
  if (req.method !== 'POST') {
    res.setHeader('content-type','application/json');
    return res.end(JSON.stringify({data:[{id:'write-fixture'}]}));
  }
  try {
    assert.equal(req.headers.authorization,undefined,'Fixture may not use a real credential');
    let bytes = ''; for await (const chunk of req) bytes += chunk;
    const body = JSON.parse(bytes);
    assert(!bytes.includes(outside.trim()),'Mac outside-root marker disclosed to the model');
    res.writeHead(200,{'content-type':'text/event-stream'});
    const i = body.messages.findLastIndex((m:any) => m.role==='user' && typeof m.content==='string' && m.content.startsWith(start));
    if (i<0 || !body.tools?.length) return res.end(sse({content:'fixture title'},'stop'));
    const id = body.messages[i].content.slice(start.length);
    const names = new Set<string>(body.tools.map((t:any) => t.function.name));
    const notesWritable = names.has(wire('host.notes_create')) || names.has(wire('host.notes_update'));
    const catalogHasWrite = names.has(wire(writeTool));
    if(surface==='standalone') assert(!names.has('run_command') && !names.has(wire('host.run_in_terminal')), 'Standalone Mac grant must not create a terminal route');
    assert.equal(notesWritable,id==='notes-enabled-no-root','Note and Mac permissions must stay separate');
    if (id === 'no-root' || id === 'notes-enabled-no-root') {
      assert(!catalogHasWrite, 'Mac write advertised without a selected root: '+surface);
      const fabricated=body.messages.slice(i+1).find((m:any)=>m.role==='tool'&&m.tool_call_id===id);
      if(!fabricated) return sendTool(res,id,writeTool,create(id,join(project,'src/no-root.txt')));
      const receipt=JSON.parse(fabricated.content);
      verifyResult(id,receipt,'not-written',/ToolNotInRequest|ToolNotAvailable|Workspace/);
      observed[id].advertised=false;
      return res.end(sse({content:complete+id},'stop'));
    }
    const results = new Map<string, any>(body.messages.slice(i+1).filter((m:any) => m.role==='tool').map((m:any) => [m.tool_call_id,JSON.parse(m.content)]));
    if (id==='swapped-root' && results.has(id)) {
      // A replaced inode revokes the old root, including the next model round.
      assert(!catalogHasWrite, 'Stale workspace still advertises Mac mutation');
    } else {
      assert(catalogHasWrite, 'Selected Mac workspace did not expose scoped write: '+surface);
      const system = body.messages.filter((m:any)=>m.role==='system').map((m:any)=>m.content).join(' ');
      assert(system.includes(project) && system.includes('selected_root'), 'Expected bound Mac root in prompt');
    }
    const test = (name: string) => name === id;
    const path = test('confirm') ? 'src/confirm.txt' :
      test('absolute-in') ? join(project,'src/absolute.txt') :
      test('absolute-out') ? join(external,'blocked.txt') :
      test('parent-out') ? '../outside/blocked.txt' :
      test('symlink-parent') ? 'alias/blocked.txt' :
      test('symlink-file') ? 'alias-file' :
      test('allow-create-parents') ? 'approved/nested/made.txt' :
      test('directory-missing') ? 'no-such-directory/blocked.txt' :
      test('swapped-root') ? 'src/swapped.txt' :
      test('reselect') ? 'src/reselected.txt' : 'src/target.txt';
    if (test('edit-ref')) {
      const readId=id+'-read';
      if(!results.has(readId)) return sendTool(res,readId,readTool,{path:'src/confirm.txt'});
      const read=results.get(readId), snapshot=structured(read);
      assert.equal(read.status,'succeeded',JSON.stringify(read));
      assert.equal(snapshot.text,payload);
      assert.equal(typeof snapshot.file_ref,'string');
      formerReference={file_ref:snapshot.file_ref,expected_version:snapshot.version};
      if(!results.has(id)) return sendTool(res,id,'host.local_edit_text',{request_key:id,...formerReference,
        edits:[{old_text:payload.trimEnd(),new_text:'ref '+payload.trimEnd()}]});
    } else if (test('replace') || test('reject')) {
      const readId = id+'-read';
      if (!results.has(readId)) return sendTool(res,readId,readTool,{path});
      const read = results.get(readId);
      assert.equal(read.status,'succeeded',JSON.stringify(read));
      const snap = structured(read);
      assert.equal(snap.text,initial);
      assert.equal(snap.version.length,68,JSON.stringify(read));
      if (!results.has(id)) return sendTool(res,id,writeTool,{request_key:id,path,text:payload,mode:'replace',expected_version:snap.version});
    } else if (test('move') || test('delete') || test('append') || test('move-outside')) {
      const filePath=test('move')?'approved/nested/made.txt':test('delete')?'src/moved.txt':'src/target.txt';
      const readId=id+'-read';
      if(!results.has(readId)) return sendTool(res,readId,readTool,{path:filePath});
      const read=results.get(readId), snapshot=structured(read);
      assert.equal(read.status,'succeeded',JSON.stringify(read));
      assert.equal(snapshot.text,payload);
      if (!results.has(id)) {
        const versioned = { request_key:id,expected_version:snapshot.version };
        if (test('append')) return sendTool(res,id,writeTool,{...versioned,path:filePath,mode:'append',text:appended});
        if (test('delete')) return sendTool(res,id,'host.local_delete',{...versioned,path:filePath});
        return sendTool(res,id,'host.local_move',{...versioned,source_path:filePath,
          target_path:test('move-outside')?join(external,'blocked.txt'):'src/moved.txt'});
      }
    } else if (test('old-reference')) {
      assert(formerReference);
      if(!results.has(id)) return sendTool(res,id,'host.local_edit_text',{request_key:id,...formerReference,
        edits:[{old_text:payload.trimEnd(),new_text:'Unapproved old root'}]});
    } else if (test('invalid-version')) {
      if(!results.has(id)) return sendTool(res,id,writeTool,{request_key:id,path,mode:'replace',text:'not written',expected_version:'zw1:'+'0'.repeat(64)});
    } else if (test('missing-path')) {
      if(!results.has(id)) return sendTool(res,id,writeTool,{request_key:id,mode:'create',text:payload});
    } else if (!results.has(id)) {
      return sendTool(res,id,writeTool,create(id,path,test('allow-create-parents')?{create_parents:true}:{}));
    }
    const successes = ['confirm','replace','absolute-in','reselect','edit-ref','allow-create-parents','move','delete','append'];
    const errors: Record<string,RegExp> = {
      'absolute-out':/PathOutsideWorkspace/,
      'move-outside':/PathOutsideWorkspace/,
      'parent-out':/PathOutsideWorkspace/,
      'symlink-parent':/WorkspaceSymlinkOrInvalidDirectory|Symlink/,
      'symlink-file':/WorkspaceSymlinkOrInvalidDirectory|Symlink/,
      'invalid-version':/SourceChanged|VersionChanged/,
      'old-reference':/InvalidFileReference|WorkspaceChanged|SourceChanged/,
      'directory-missing':/NotFound|Missing|NoSuch/,
      'missing-path':/path|Argument/i,
      'swapped-root':/Stale|Changed|Workspace.*Unavailable|Identity|ScopeChanged/,
    };
    verifyResult(id,results.get(id),successes.includes(id)?'succeeded':'not-written',errors[id]);
    res.end(sse({content:complete+id},'stop'));
  } catch (error) {
    fixtureError = error;
    if (!res.headersSent) res.writeHead(500);
    res.end();
  }
});
let app: ChildProcess|undefined, peer: ChildProcess|undefined, appDone: Promise<unknown>|undefined, peerDone: Promise<unknown>|undefined;
const shown = (n:any) => n && !n.hidden && n.visible!==false && (n.effective_opacity ?? n.opacity ?? 1)>0.5 && n.rect?.w>0 && n.rect?.h>0;
const flatten = (v:any):any[] => Array.isArray(v) ? v.flatMap(flatten) : v ? [v,...flatten(v.children??[])] : [];
const renderText = (v:any) => flatten(v).filter(shown).map(n=>n.text??'').join(' ');
const unchanged = async () => {
  assert.equal(await readFile(sentinel,'utf8'),outside);
  await assert.rejects(stat(join(external,'blocked.txt')),{code:'ENOENT'});
  await assert.rejects(stat(join(project,'no-such-directory')),{code:'ENOENT'});
  await assert.rejects(stat(join(project,'src/no-root.txt')),{code:'ENOENT'});
};
try {
  for (const folder of [rpc,join(project,'src'),external,join(data,'credentials'),join(lib,'documents')]) await mkdir(folder,{recursive:true,mode:0o700});
  await writeFile(join(data,'credentials/.local-storage'),'1',{mode:0o600});
  await writeFile(join(project,'src/target.txt'),initial);
  await writeFile(sentinel,outside);
  await symlink(external,join(project,'alias'));
  await symlink(sentinel,join(project,'alias-file'));
  // This read-only Note is deliberately unrelated to the Mac-root grant.
  await writeFile(join(lib,'library.json'), JSON.stringify({id:library,name:'fixture notes',ai_readable:true,ai_writable:noteWritable,folders:[]}));
  await new Promise<void>(ok=>server.listen(0,'127.0.0.1',ok));
  const addr = server.address(); assert(addr && typeof addr!=='string');
  await writeFile(join(data,'config.toml'),`[meta]
config_revision=1
[updates]
auto_check=false
[ai]
default_provider="write-fixture"
permission_mode="confirm"
execution_mode="isolated_exec"
[[ai.providers]]
id="write-fixture"
kind="openai_compat"
enabled=true
endpoint="http://127.0.0.1:${addr.port}/v1/chat/completions"
[[ai.providers.models]]
name="write-fixture"
default=true
context_window=200000
[ssh]
auto_shell_integration=false
auto_reconnect=false
`);
  if (surface==='ssh') {
    // Never execute received data. Log SSH exec and shell input to prove no
    // Mac write payload is forwarded to this actual authenticated transport.
    const base=await readFile(join(repo,'e2e/ai_remote_picker_peer.py'),'utf8');
    const src=base.replace(' def check_channel_shell_request(self,ch):',` def check_channel_exec_request(self,ch,command):
  with (o/'exec.jsonl').open('a') as f:f.write(json.dumps(command.decode(errors='replace'))+'\\n')
  return False
 def check_channel_shell_request(self,ch):`).replace('   if channel is not None:channels.append(channel)',`   if channel is not None:channels.append(channel)
   for owned in channels:
    if owned.recv_ready():
     with (o/'shell.jsonl').open('a') as f:f.write(json.dumps(owned.recv(65536).decode(errors='replace'))+'\\n')`);
    assert.notEqual(src,base);
    const stub=join(root,'peer.py'); await writeFile(stub,src);
    const folder=join(root,'peer');
    peer=spawn(process.env.ZW_TEST_PYTHON??'python3',[stub,'--out',folder],{stdio:['ignore','ignore','inherit']});
    peerDone=new Promise(resolve=>peer!.once('close',resolve));
    let ready: {port:number,known_host:string}|undefined;
    for(let i=0;i<200&&!ready&&peer.exitCode==null;i++){
      try {ready=JSON.parse(await readFile(join(folder,'ready.json'),'utf8'));}
      catch {await new Promise(resolve=>setTimeout(resolve,50));}
    }
    assert(ready,'SSH loopback peer did not start');
    await writeFile(join(data,'known_hosts'),ready.known_host);
    await writeFile(join(data,'hosts.toml'),`[registry]
schema_version=2
revision=1
next_connection_id=2
next_group_id=1
[[hosts]]
connection_id=1
revision=1
protocol="ssh"
auth_mode="password"
options={strict_host_key=true}
name="Native Workspace SSH fixture"
host="127.0.0.1"
port=${ready.port}
user="fixture"
auth={password="ai-readonly"}
`);
  }
  const env={...process.env,ZEROWORK_DATA_DIR:data,ZENIT_E2E_FILE_RPC_DIR:rpc,ZW_TEST_WORKSPACE_PICK_DIRECTORY:project,
    ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1',ZW_TEST_CREDENTIAL_RESPONSE:'cancel',
    OPENAI_API_KEY:'',ANTHROPIC_API_KEY:'',ZDOTDIR:root};
  for (const key of ['ZEROWORK_AI_MOCK','ZEROWORK_AI_ENDPOINT','ZEROWORK_AI_MODEL','ZEROWORK_AI_PROVIDER']) delete env[key];
  process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
  const h=await import(pathToFileURL(join(prefix,'share/zenit/harness/client.ts')).href);
  const visible=(id:string)=>h.waitFor(async()=>{if(fixtureError)throw fixtureError;return (await h.query(id)).find(shown)??null},15000);
  const click=async (id:string)=>{
    step='click '+id;
    const n=await visible(id);
    assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok,id);
  };
  const launch=async ()=>{
    app=spawn(binary,[],{ env, stdio:['ignore','ignore','pipe'] });
    app.stderr?.on('data',bytes=>{log=(log+String(bytes)).slice(-4000)});
    appDone=new Promise(resolve=>app!.once('close',resolve));
    await h.waitForServerReady(16000);
    assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid),app.pid);
    assert((await h.resizeWindow(1520,900)).ok);
  };
  const openAI=async ()=>{
    if(surface==='standalone'){
      await click('toolbar.new_session');await click('session.menu.ai');await visible('ai.workspace.shell');
    }else{
      await click('workspace.empty.local');await visible('terminal.surface');
      if(surface==='ssh'){
        if((await h.query('sidebar.rail.expand')).some(shown)) await click('sidebar.rail.expand');
        await click('sidebar.host');await h.key('return');
        await h.waitFor(async()=>{
          const q=(await h.query('plugin.challenge.secret')).find(shown);
          if(q){await h.clickAt(q.rect.x+q.rect.w/2,q.rect.y+q.rect.h/2);await h.type_('ai-readonly');
            const submit=(await h.query('plugin.challenge.submit')).find(shown);
            if(submit)await h.clickAt(submit.rect.x+submit.rect.w/2,submit.rect.y+submit.rect.h/2);}
          const tabs=flatten((await h.query('tabs.strip')).find(shown)).filter(n=>shown(n)&&/^tabs\.tab\.\d+$/.test(n.test_id??''));
          return tabs.length===2&&(await h.query('terminal.input')).some(shown)&&!(await h.query('connection.progress')).some(shown)||null;
        },30000);
      }
      await click('ai.strip');
    }
    await visible('ai.panel');
  };
  const choose=async ()=>{
    if(surface==='standalone') await click('ai.workspace.workspace');
    else {await click('ai.composer.attachment');await click('ai.attachment.workspace');}
    await h.waitFor(async()=>renderText(await h.query('ai.workspace.name')).includes('Example')||
      renderText(await h.query('ai.workspace.workspace')).includes('Example')||null,15000);
  };
  const submit=async (name:string)=>{
    step='submit '+name;
    await click('ai.prompt');
    assert((await h.type_(start+name)).ok);
    await click('ai.send');
  };
  const finish=async (name:string,noApproval=false)=>{
    step='finish '+name;
    let followed=false;
    await h.waitFor(async()=>{
      if(fixtureError)throw fixtureError;
      if(noApproval) assert(!(await h.query('ai.interaction.approve')).some(shown),'Unexpected composer approval: '+name);
      if (!(await h.query('ai.stop')).some(shown) && observed[name]) {
        const panel = await h.query('ai.panel');
        if (renderText(panel).includes(complete+name)) return true;
        if (!followed) {
          followed=true;
          const jump=(await h.query('ai.new_message')).find(shown);
          if(jump) await h.clickAt(jump.rect.x+jump.rect.w/2,jump.rect.y+jump.rect.h/2);
          else {
            const viewport=(await h.query('ai.conversation.viewport')).find(shown);
            if(viewport) await h.scrollAt(viewport.rect.x+viewport.rect.w/2,viewport.rect.y+viewport.rect.h/2,0,12000);
          }
        }
      }
      return null;
    },25000);
    assert(observed[name],name+' did not have a verified provider receipt');
    executions.push(name);
    await unchanged();
  };
  const auto = async()=>{
    await click('ai.composer.permission');await click('ai.permission.auto');
  };
  const confirm = async()=>{
    await submit('confirm');await visible('ai.interaction.approve');
    assert(renderText(await h.query('ai.interaction.target')).includes(join(project,'src/confirm.txt')));
    await assert.rejects(stat(join(project,'src/confirm.txt')),{code:'ENOENT'});
    await click('ai.interaction.approve');await finish('confirm');
    assert.equal(await readFile(join(project,'src/confirm.txt'),'utf8'),payload);
  };
  await launch();await openAI();
  if (noteWritable) {
    await submit('notes-enabled-no-root');await finish('notes-enabled-no-root',true);
  } else if (part==='permission') {
    await submit('no-root');await finish('no-root',true);
    await choose();
    await confirm();
    await submit('reject');await visible('ai.interaction.reject');
    assert.equal(await readFile(join(project,'src/target.txt'),'utf8'),initial);
    await click('ai.interaction.reject');await finish('reject');
    assert.equal(await readFile(join(project,'src/target.txt'),'utf8'),initial);
    await auto();
    await submit('replace');await finish('replace',true);
    await submit('invalid-version');await finish('invalid-version',true);
    assert.equal(await readFile(join(project,'src/target.txt'),'utf8'),payload);
  } else if (part==='paths') {
    await choose();await auto();
    for (const name of ['absolute-in','allow-create-parents','absolute-out','parent-out','symlink-parent','symlink-file','directory-missing','missing-path']) {
      await submit(name);await finish(name,true);
    }
    assert.equal(await readFile(join(project,'src/absolute.txt'),'utf8'),payload);
    assert.equal(await readFile(join(project,'approved/nested/made.txt'),'utf8'),payload);
  } else if (part==='scope') {
    await choose();await confirm();await auto();
    await submit('edit-ref');await finish('edit-ref',true);
    assert.equal(await readFile(join(project,'src/confirm.txt'),'utf8'),'ref '+payload);
    await click('ai.composer.permission');await click('ai.permission.confirm');
    await submit('swapped-root');await visible('ai.interaction.approve');
    await rename(project,former);await mkdir(join(project,'src'),{recursive:true});
    await click('ai.interaction.approve');await finish('swapped-root');
    for (const dir of [former,project]) await assert.rejects(stat(join(dir,'src/swapped.txt')),{code:'ENOENT'});
    await choose();await auto();
    await submit('reselect');await finish('reselect',true);
    await submit('old-reference');await finish('old-reference',true);
    assert.equal(await readFile(join(former,'src/confirm.txt'),'utf8'),'ref '+payload);
    assert.equal(await readFile(join(project,'src/reselected.txt'),'utf8'),payload);
    await assert.rejects(stat(join(former,'src/reselected.txt')),{code:'ENOENT'});
  } else {
    await choose();await auto();
    await submit('allow-create-parents');await finish('allow-create-parents',true);
    await submit('move');await finish('move',true);
    await assert.rejects(stat(join(project,'approved/nested/made.txt')),{code:'ENOENT'});
    assert.equal(await readFile(join(project,'src/moved.txt'),'utf8'),payload);
    await submit('delete');await finish('delete',true);
    await assert.rejects(stat(join(project,'src/moved.txt')),{code:'ENOENT'});
    await submit('replace');await finish('replace',true);
    await submit('move-outside');await finish('move-outside',true);
    assert.equal(await readFile(join(project,'src/target.txt'),'utf8'),payload);
    await submit('append');await finish('append',true);
    assert.equal(await readFile(join(project,'src/target.txt'),'utf8'),payload+appended);
  }
  assert(!/keychain-access|keychain prompt/i.test(log));
  if(surface==='ssh'){
    for(const stream of ['exec','shell','opens','reads']){
      const trace=await readFile(join(root,'peer',stream+'.jsonl'),'utf8').catch((e:any)=>{if(e.code==='ENOENT')return '';throw e});
      assert(!trace.includes(payload.trim())&&!trace.includes(project)&&!trace.includes('target.txt')&&!trace.includes('confirm.txt'),stream+' leaked Mac file work');
    }
  }
  console.log(JSON.stringify({status:'passed',surface,part:part??'notes',executions,observed}));
} catch (error) {
  console.error(JSON.stringify({status:'failed',surface,part:part??'notes',step,executions,observed,error:String(fixtureError??error),log}));
  process.exitCode=1;
} finally {
  if(app?.exitCode===null&&app.signalCode===null){app.kill();await appDone}
  if(peer?.exitCode===null&&peer.signalCode===null){peer.kill();await peerDone}
  server.closeAllConnections();
  if(server.listening)await new Promise<void>(resolve=>server.close(()=>resolve()));
  await rm(root,{recursive:true,force:true,maxRetries:8,retryDelay:150});
}
