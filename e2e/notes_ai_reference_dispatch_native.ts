/** Native menu → assistant → composer → real host.notes_read → captured provider request.
 * Run twice with ZW_NOTE_ASSISTANT=standalone|attached and ZW_AI_TEST_PREFIX pointing to a test build.
 * The local provider never requests tools: a successful read proves host-side automatic dispatch.
 */
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { spawn } from 'node:child_process';
import { mkdir, mkdtemp, open, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const mode = process.env.ZW_NOTE_ASSISTANT ?? 'standalone';
assert(['standalone', 'attached'].includes(mode));
const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const root = await realpath(await mkdtemp('/tmp/zw-note-reference-'));
const rpc = join(root, 'rpc'), data = join(root, 'data');
const out = resolve(process.argv[2] ?? join('/tmp', 'zw-note-reference-evidence-' + mode));
const lib = '1'.repeat(32), other = '2'.repeat(32), note = 'a'.repeat(32), confidential = 'b'.repeat(32);
const base = join(data, 'notes/libraries');
let failure: unknown, completed = 0, seen = 0;
const seenIds: string[] = [];
const marker = 'PRIVATE-CURRENT-REVISION-', secret = 'DO-NOT-DELIVER-PRIVATE-CONTENT';
const srv = createServer(async (req, res) => {
  if (req.method !== 'POST') return res.end('{"data":[{"id":"note-ref"}]}');
  try {
    let raw = ''; for await (const bytes of req) raw += bytes;
    const body = JSON.parse(raw);
    if (/REF_(OK|BAD|DENIED)/.test(raw)) {
      assert(!raw.includes(secret));
      const ix = body.messages.findLastIndex((m: any) => m.role === 'user' && /^REF_(OK|BAD|DENIED)/.test(m.content));
      assert(ix >= 0);
      const prompt = body.messages[ix].content;
      const messages = body.messages.slice(ix + 1);
      const calls = messages.flatMap((m:any)=>m.tool_calls ?? []);
      assert(calls.length === 1 && calls[0].function.name === 'host__notes_uread', JSON.stringify(messages));
      const args = JSON.parse(calls[0].function.arguments);
      const good = prompt.startsWith('REF_OK');
      assert.equal(args.library_id, prompt.startsWith('REF_BAD') ? other : lib);
      assert.equal(args.note_id, good || prompt.startsWith('REF_BAD') ? note : confidential);
      const result = messages.find((m:any)=>m.role==='tool' && m.tool_call_id===calls[0].id);
      assert(result, 'read receipt must precede the first provider request');
      if (good) {
        assert(result.content.includes(marker + '2'));
        assert(result.content.includes('notes:' + lib + ':' + note + ':2:0:'));
        assert(!result.content.includes('AFTER-PAGE-LIMIT'));
      } else {
        assert(!raw.includes(marker), 'past note plaintext must not be replayed');
        assert(!result.content.includes('succeeded'));
      }
      seen++; seenIds.push(calls[0].id);
    }
    res.writeHead(200, {'content-type':'text/event-stream'});
    res.end('data: '+JSON.stringify({choices:[{index:0,delta:{content:'REFERENCE_RECEIVED'},finish_reason:'stop'}]})+'\n\ndata: [DONE]\n\n');
  } catch (e) { failure=e; res.statusCode=500; res.end(); }
});
await new Promise<void>(ok=>srv.listen(0,'127.0.0.1',ok));
const addr = srv.address(); assert(addr && typeof addr !== 'string');
const dirFor = (id:string) => join(base,id,'documents');
for (const d of [out, rpc, dirFor(lib), dirFor(other), join(data,'credentials')]) await mkdir(d,{recursive:true,mode:0o700});
await writeFile(join(data,'credentials/.local-storage'),'1',{mode:0o600});
await writeFile(join(data,'config.toml'),`[meta]\nconfig_revision=1\n[updates]\nauto_check=false\n[ai]\ndefault_provider="notes"\npermission_mode="confirm"\n[[ai.providers]]\nid="notes"\nkind="openai_compat"\nendpoint="http://127.0.0.1:${addr.port}/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="note-ref"\ncontext_window=200000\ndefault=true\n`);
const library = async (id:string, enabled:boolean) => writeFile(join(base,id,'library.json'),JSON.stringify({id,name:'Lib'+id[0],ai_readable:enabled,ai_writable:false,folders:[]}));
await library(lib,true);await library(other,true);
const create = async (id:string,txt:string,revision:number) => writeFile(join(dirFor(lib),id+'.json'),JSON.stringify({id,library_id:lib,folder_id:null,title:'same title',body_md:txt,read_only:false,revision,created_at:1796000000000,updated_at:1796000000000+revision}));
await create(note,marker+'1',1); await create(confidential,secret,1);
process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
const h=await import(pathToFileURL(join(prefix,'share/zenit/harness/client.ts')).href);
const log=await open(join(out,'app.log'),'w');
const app=spawn(join(prefix,'bin/zerowork'),[],{cwd:root,env:{...process.env,HOME:root,CFFIXED_USER_HOME:root,ZDOTDIR:root,ZEROWORK_DATA_DIR:data,ZEROWORK_AUTOCONNECT:'0',ZW_TEST_CREDENTIAL_RESPONSE:'cancel',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1',OPENAI_API_KEY:'',ANTHROPIC_API_KEY:''},stdio:['ignore',log.fd,log.fd]});
const ended=new Promise<void>((ok,no)=>{app.once('close',()=>ok());app.once('error',no)});
const visible=(n:any)=>n&&!n.hidden&&n.visible!==false&&(n.effective_opacity??n.opacity??1)>0&&n.rect?.w>0&&n.rect?.h>0;
const click=async(id:string)=>{const n=await h.waitFor(async()=>(await h.query(id)).find(visible)??null,12000);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok,id)};
const query = async(id:string) => { const v=await h.query(id).catch(()=>[]); return Array.isArray(v)?v:[]; };
let passed=false;
try {
  await h.waitForServerReady(30000);assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid),app.pid);
  await h.resizeWindow(1440,1000);
  if(mode==='standalone'){await click('toolbar.new_session'); await click('session.menu.ai');}
  else {await click('workspace.empty.local');await click('ai.strip');}
  for (const [label,l,n] of [['OK',lib,note],['BAD',other,note],['DENIED',lib,confidential]]) {
    const prompt='REF_'+label+' [same title](zerowork://note/'+l+'/'+n+')';
    await click('ai.prompt');assert((await h.type_(prompt)).ok);
    await h.sleep(200);assert.equal(seen,completed,'drafting a link must not send any request');
    if(label==='OK') await create(note,marker+'2\n'+'x'.repeat(5000)+'AFTER-PAGE-LIMIT',2);
    if(label==='DENIED') await library(lib,false);
    assert((await h.key('return')).ok);
    await h.waitFor(async()=>{if(failure)throw failure;return seen===completed+1&&!(await h.query('ai.stop')).some(visible)||null},25000);
    completed++;
  }
  assert.equal(new Set(seenIds).size,3);
  passed=true;
} catch (e) { failure ??= e; console.error(failure); throw e; } finally {
  if(!passed) await h.screenshot(join(out,'failure.png')).catch(()=>{});
  await h.request('POST','/zerowork/windows',{action:'quit'}).catch(()=>{});
  const alive=()=>app.exitCode===null&&app.signalCode===null;
  const end=Date.now()+10000;
  while(alive()&&Date.now()<end){for(const id of ['local.close.accept','session.close.accept']) if((await query(id)).some(visible)) await click(id);await Promise.race([ended,h.sleep(100)]);}
  if(alive())app.kill('SIGTERM');await Promise.race([ended,h.sleep(1500)]);
  srv.closeAllConnections();await new Promise<void>(ok=>srv.close(()=>ok()));await log.close();
  await writeFile(join(out,'report.json'),JSON.stringify({mode,passed,completed,seenIds,error:failure?String(failure):undefined},null,2));
  if(!alive())await rm(root,{recursive:true,force:true});
}
console.log('PASS '+mode+': latest scoped receipt, cross-library refusal, revocation, no historical plaintext and no pre-submit dispatch.');
