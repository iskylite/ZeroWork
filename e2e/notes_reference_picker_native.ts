// Native menu → private system pasteboard → attached composer; slash selection
// must produce byte-identical Markdown. No model, terminal, user keys or clipboard.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const root = await realpath(await mkdtemp('/tmp/zw-note-reference-ui-'));
const rpc = join(root, 'rpc'), data = join(root, 'data');
process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
const h = await import(pathToFileURL(join(prefix, 'share/zenit/harness/client.ts')).href);
const lib = '11111111111111111111111111111111', id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const title = '集群配置', markdown = '['+title+'](zerowork://note/'+lib+'/'+id+')';
const dirs = join(data, 'notes/libraries', lib, 'documents');
for (const dir of [rpc, dirs, join(data, 'credentials')]) await mkdir(dir, {recursive:true, mode:0o700});
await writeFile(join(data,'credentials/.local-storage'), '1', {mode:0o600});
await writeFile(join(data,'config.toml'), '[meta]\nconfig_revision=1\n[updates]\nauto_check=false\n');
await writeFile(join(dirs,'../library.json'), JSON.stringify({id:lib, name:'验证目录', ai_readable:true, folders:[]}));
await writeFile(join(dirs,id+'.json'),JSON.stringify({id,library_id:lib,folder_id:null,title,body_md:'这段正文不应出现在剪贴板或草稿中',read_only:true,revision:1,updated_at:1,created_at:1}));
const app = spawn(join(prefix,'bin/zerowork'),[],{cwd:root,env:{...process.env,HOME:root,CFFIXED_USER_HOME:root,ZEROWORK_DATA_DIR:data,ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1',ZW_TEST_CREDENTIAL_RESPONSE:'cancel',ZW_TEST_NOTES_CLIPBOARD:'rich-table',OPENAI_API_KEY:'',ANTHROPIC_API_KEY:''},stdio:['ignore','ignore','pipe']});
let log='', phase='launch';
app.stderr.on('data', c=>{log=(log+String(c)).slice(-30000);});
const ended = new Promise<number|null>((ok,fail)=>{app.once('close',ok); app.once('error',fail);});
const shown=(n:any)=>n && !n.hidden && n.visible!==false && (n.effective_opacity??n.opacity??1)>0 && n.rect?.w>0 && n.rect?.h>0;
const visible=(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,12000);
const click=async(id:string)=>{phase='click '+id; const n=await visible(id);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok);};
try {
  await h.waitForServerReady(30000);
  assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid), app.pid);
  // Stop before any copy/paste if the binary does not positively attest to an isolated pasteboard.
  await h.waitFor(async()=>log.includes('ZW_TEST_NOTES_CLIPBOARD_PRIVATE') || null,5000);
  await h.resizeWindow(1100,760);
  await click('toolbar.new_session');await click('session.menu.notes');await visible('notes.workspace');
  const row=await visible('notes.document.select');
  await h.mouseMove(row.rect.x+18,row.rect.y+row.rect.h/2);
  await click('notes.document.more');assert((await h.key('enter')).ok);
  await click('toolbar.new_session');await click('session.menu.local');await click('ai.strip');await click('ai.prompt');
  phase='paste read-only note link';assert((await h.key('v',{cmd:true})).ok);
  await h.waitFor(async()=>(await h.inputState('ai.prompt')).buffer===markdown || null,6000);
  phase='choose slash reference';assert((await h.key('a',{cmd:true})).ok);assert((await h.type_('/引用笔记 集群')).ok);
  // A popup is queryable early in its opening animation. Its queried rect
  // still describes the final layout while the visual hit target is scaling.
  // Wait for the visible interactive frame before sending a native click.
  const match=await h.waitFor(async()=>(await h.query('ai.note_picker.note')).find(
    (n:any)=>shown(n) && (n.effective_opacity??n.opacity??1)>=0.999
  )??null,12000);
  phase='mouse select note';
  assert((await h.clickAt(match.rect.x+match.rect.w/2,match.rect.y+match.rect.h/2)).ok);
  await h.waitFor(async()=>(await h.inputState('ai.prompt')).buffer===markdown+'\n' || null,6000);
  console.log('PASS: read-only Note row menu uses the same library-scoped link as /引用笔记 in the actual attached composer, with Notes authority independent from terminal tools.');
} catch(err) {console.error(phase,log.slice(-500));throw err;}
finally {
  if(app.exitCode===null && app.signalCode===null) {
    try {await h.request('POST','/zerowork/windows',{action:'quit'});} catch {}
    let timer: NodeJS.Timeout | undefined;
    try {await Promise.race([ended,new Promise<void>(ok=>{timer=setTimeout(ok,7000);})]);} finally {clearTimeout(timer);}
    if(app.exitCode===null && app.signalCode===null) {app.kill('SIGTERM');await ended;}
  }
  await rm(root,{recursive:true,force:true});
}
