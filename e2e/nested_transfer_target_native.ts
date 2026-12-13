/** Real SSH PTYs and production @up / @dl via the terminal, with a test-mode file selection.
 * Usage: ZW_TEST_PYTHON=<paramiko-python> node e2e/nested_transfer_target_native.ts <build-prefix> <output-dir> [--local|--three]
 */
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createHash,randomBytes} from 'node:crypto';
import {mkdir,mkdtemp,open,readFile,writeFile,rm,readdir} from 'node:fs/promises';
import {join,resolve} from 'node:path';

const local=process.argv.includes('--local'),three=process.argv.includes('--three');
assert(!(local&&three),'Choose either --local or --three');
const layers=local?1:three?3:2;
const prefix=resolve(process.argv[2]),out=resolve(process.argv[3]);
await mkdir(out,{recursive:false});
const iso=await mkdtemp('/private/tmp/zw-nested-transfer-');
const home=join(iso,'peer','home'),middle=join(home,'middle'),target=join(home,'inner'),downloads=join(iso,'downloads');
const uploadName="upload 'binary' sample.bin", uploadPath=join(iso,uploadName);
const digest=(bytes:Buffer)=>createHash('sha256').update(bytes).digest('hex');
await Promise.all(['data','rpc','downloads','zdot'].map(name=>mkdir(join(iso,name))));
await writeFile(join(iso,'zdot','.zshrc'),"PS1='local-fixture> '\n");

process.env.ZENIT_E2E_FILE_RPC_DIR=join(iso,'rpc');
const h=await import(join(prefix,'share/zenit/harness/client.ts'));
const python=process.env.ZW_TEST_PYTHON??'python3';
const peerLog=await open(join(out,'peer.log'),'w');
const peer=spawn(python,['e2e/ssh_nested_shell_peer.py','--out',join(iso,'peer'),'--nested-ssh'],{stdio:['ignore',peerLog.fd,peerLog.fd]});
const peerEnded=new Promise(r=>peer.once('close',r));
let app:any,appEnded:any,appLog:any;
const report:any={status:'running',route:local?'local → SSH':three?'SSH → SSH → SSH':'SSH → SSH',checks:[],captures:[],scope:'Isolated loopback SSH and synthetic native Harness; no real user hosts or data.'};
const flat=(n:any):any[]=>Array.isArray(n)?n.flatMap(flat):n?[n,...(n.children??[]).flatMap(flat)]:[];
// Recycled glyph nodes may be interleaved with the row's clock and action icons.
const text=(n:any)=>flat(n).filter((v:any)=>v.text&&shown(v))
 .sort((a:any,b:any)=>a.rect.y-b.rect.y||a.rect.x-b.rect.x)
 .map((v:any)=>v.text).join('');
const shown=(n:any)=>n&&n.visible!==false&&!n.hidden&&(n.effective_opacity??1)>0&&n.rect?.w>0&&n.rect?.h>0;
const visible=(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,15000);
const click=async(id:string)=>{const n=await visible(id);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok)};
const state=async()=>JSON.parse(await readFile(join(iso,'peer','state.json'),'utf8'));
const command=async(value:string)=>{await click('terminal.surface');assert((await h.type_(value)).ok);assert((await h.key('return')).ok)};
const palette=async()=>{await click('terminal.surface');assert((await h.key('p',{cmd:true,shift:true})).ok);await visible('terminal.commands')};
const builtin=async(value:string)=>{await palette();assert((await h.type_(value)).ok);assert((await h.key('return')).ok)};
const typedBuiltin=async(value:string)=>{
 await click('terminal.surface');
 assert((await h.type_('@')).ok);
 await visible('terminal.commands');
 assert((await h.type_(value)).ok);
 assert((await h.key('return')).ok);
};
const promptMarker=async(name:string)=>{
 await command("pwd > "+join(target,name)+" && echo ZWPTY_''"+name);
 await h.waitFor(async()=> (await readFile(join(target,name),'utf8')).trim()===target||null,10000);
 await h.sleep(350);
};
const hint=(value:string)=>h.waitFor(async()=>(await h.query('terminal.command.output')).find((n:any)=>shown(n)&&text(n).includes(value))??null,20000);
const capture=async(name:string)=>{await h.mouseMove(5,5);assert((await h.screenshot(join(out,name+'.png'))).ok);const nodes:any={};for(const id of ['terminal.surface','terminal.commands','terminal.command.record','terminal.command.output'])nodes[id]=await h.query(id);await writeFile(join(out,name+'.json'),JSON.stringify(nodes,null,2));report.captures.push(name)};
try{
 const ready=await h.waitFor(async()=>{try{return JSON.parse(await readFile(join(iso,'peer','ready.json'),'utf8'))}catch{return null}},15000);
 // Distinct bytes under the same name on the parent catch accidental parent routing.
 const source=randomBytes(131087),inner=randomBytes(98321),parent=Buffer.from('parent must remain intact');
 await mkdir(target);
 if(three){
  await mkdir(middle);
  await writeFile(join(middle,'download.bin'),'middle must remain intact');
 }
 await writeFile(uploadPath,source);
 await writeFile(join(home,'download.bin'),parent);
 await writeFile(join(target,'download.bin'),inner);
 const cancelSource=await open(join(target,'cancel.bin'),'wx');
 await cancelSource.truncate(16*1024*1024);await cancelSource.close();
 await writeFile(join(iso,'data','config.toml'),'[meta]\nconfig_revision=1\n[ui]\ntheme="dark"\n[ssh]\nauto_reconnect=false\nauto_shell_integration=true\n');
 await writeFile(join(iso,'data','hosts.toml'),`[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="ssh"\nauth_mode="password"\noptions={strict_host_key=true}\nname="Nested transfer fixture"\nhost="127.0.0.1"\nport=${ready.port}\nuser="${ready.user}"\nauth={password="${ready.password}"}\n`);
 appLog=await open(join(out,'app.log'),'w');
 app=spawn(join(prefix,'bin/zerowork'),[],{env:{...process.env,ZDOTDIR:join(iso,'zdot'),ZW_TEST_PTY_UPLOAD_FILE:uploadPath,ZW_TEST_PTY_DOWNLOAD_DIRECTORY:downloads,ZEROWORK_DATA_DIR:join(iso,'data'),ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',appLog.fd,appLog.fd]});
 appEnded=new Promise(r=>app.once('close',r));await h.waitForServerReady(60000);await h.resizeWindow(1280,800);
 assert.equal(Number(JSON.parse(await readFile(join(iso,'rpc','owner.json'),'utf8')).pid),app.pid);
 if(local){
  await click('workspace.empty.local');await visible('terminal.surface');
  await h.waitFor(async()=>text(await h.query('terminal.surface')).includes('local-fixture')||null,15000);
 }else{
  const row=await visible('sidebar.host');await h.mouseMove(row.rect.x+row.rect.w-18,row.rect.y+row.rect.h/2);await click('sidebar.host.connect');
  await h.waitFor(async()=>{const modal=(await h.query('plugin.challenge.modal')).find(shown);if(modal){if(flat(modal).some((n:any)=>n.test_id==='plugin.challenge.choice.1'&&shown(n)))await click('plugin.challenge.choice.1');else if(flat(modal).some((n:any)=>n.test_id==='plugin.challenge.secret'&&shown(n))){await click('plugin.challenge.secret');await h.type_(ready.password);await click('plugin.challenge.submit')}}try{return (await state()).contexts.length===1||null}catch{return null}},30000);
  await builtin('shell');await hint('已接入层级 1');
 }
 const attach=async(depth:number)=>{
  await builtin('shell attach');
  await h.waitFor(async()=> (await state()).contexts.length===depth||null,25000);
  await hint('当前 Shell 已就绪');
  await h.sleep(350);
 };
 for(let layer=local?1:2;layer<=layers;layer++){
  const cwd=layer===layers?target:middle;
  await command(`ssh -F /dev/null -i "${join(home,'nested-test-key')}" -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o IdentitiesOnly=yes -p ${ready.port} shell-fixture@127.0.0.1`);
  await h.waitFor(async()=> (await state()).shell_channels===layer||null,15000);
  await h.sleep(350);
  await command('cd '+cwd+' && pwd > entered');
  await h.waitFor(async()=> (await readFile(join(cwd,'entered'),'utf8')).trim()===cwd||null,10000);
  await h.sleep(350);
  if(layer<layers)await attach(layer);
 }
 // Like a ZLE keymap hook, enable application cursor keys on the normal editing screen.
 await command("printf '\\033[?1h'");await h.sleep(350);
 await typedBuiltin('ts off');await hint('已关闭时间戳');
 report.checks.push('Line-start @ opens the palette and @ts off executes before inner-shell attachment.');
 await command("printf '\\033[?1l'");await h.sleep(350);
 await palette();await capture('01-nested-explicit-palette');await h.key('escape');
 report.checks.push('Cmd+Shift+P opens the local builtin palette before inner-shell attachment.');
 await typedBuiltin('dl ./download.bin');
 await hint('已完成 · 下载');
 report.download_sha256=digest(await readFile(join(downloads,'download.bin')));
 assert.equal(report.download_sha256,digest(inner));
 assert.deepEqual(await readFile(join(home,'download.bin')),parent);
 await promptMarker('after-download');
 await capture('02-unattached-download');
 report.checks.push('Unattached @dl uses the current directory and matches the inner file, despite a different parent file with the same name.');
 if(!local)await attach(layers);
 await typedBuiltin('up');await hint('已完成 · 上传');
 report.upload_sha256=digest(await readFile(join(target,uploadName)));
 assert.equal(report.upload_sha256,digest(source));
 assert(!(await readdir(home)).includes(uploadName));
 if(three){
  assert.equal(await readFile(join(middle,'download.bin'),'utf8'),'middle must remain intact');
  assert(!(await readdir(middle)).includes(uploadName));
 }
 await promptMarker('after-upload');
 await capture('03-upload');
 report.checks.push('A binary upload with shell punctuation in its name matches the local SHA-256 on the inner host only.');
 await typedBuiltin('dl ./cancel.bin');await hint('传输中 · 下载');
 await click('toolbar.transfers');await click('transfer.task.cancel');
 await hint('已取消 · 下载');await click('toolbar.transfers');
 assert.deepEqual(await readdir(downloads),['download.bin']);
 await promptMarker('after-cancel');
 report.checks.push('Cancelling a live download releases terminal input and leaves neither partial nor final file.');
 if(!local){
  await palette();await h.type_('dl /tmp/');await h.key('right');await h.key('tab');await hint('连接路径');
 }
 const current=await h.waitFor(state);assert.deepEqual(current.errors,[]);
 assert.equal(current.shell_channels,layers);
 report.checks.push('No additional shell, SFTP subsystem or user exec request was opened.');
 for(let layer=layers-1;layer>=1;layer--){
  await command('exit');await h.sleep(400);await builtin('shell');
  // Only the newest output can confirm the parent, as the first @shell record may still be visible.
  await h.waitFor(async()=>{const latest=(await h.query('terminal.command.output')).filter(shown).sort((a:any,b:any)=>b.rect.y-a.rect.y)[0];return latest&&text(latest).includes('已接入层级 '+layer)||null},15000);
  await capture('04-parent-restored-'+layer);
  report.checks.push('Exiting inner SSH restores the attached Shell at layer '+layer+'.');
 }
 await command('exit');await h.sleep(400);
 if(local){
  await command('exit');await click('local.ended.close');
 }
 const history=join(iso,'data','logs');
 const recordings=await h.waitFor(async()=>{
  const files=(await readdir(history,{recursive:true})).filter(name=>/\.(cast|raw)$/.test(name));
  const logs=await Promise.all(files.map(name=>readFile(join(history,name),'utf8')));
  return logs.some(log=>log.includes('ZWPTY_after-cancel'))?logs:null;
 },12000);
 for(const log of recordings){
  assert.doesNotMatch(log,/ZW1[0-9a-f]{32}:|python3 -IS -c/);
  for(const payload of [source,inner])assert(!log.includes(payload.subarray(0,48).toString('base64url')));
 }
 report.checks.push('The terminal recording includes the post-cancellation command without transfer frames, helper bootstrap or file payloads.');
 report.status='passed';
}catch(e){report.status='failed';report.error=e instanceof Error?e.stack:String(e);process.exitCode=1;await capture('failure').catch(()=>{})}
finally{
 if(app&&app.exitCode===null){app.kill('SIGTERM');await Promise.race([appEnded,h.sleep(3000)]);if(app.exitCode===null&&app.signalCode===null){app.kill('SIGKILL');await appEnded}}if(appLog)await appLog.close();
 peer.kill('SIGTERM');await peerEnded;await peerLog.close();await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));console.log(JSON.stringify(report));await rm(iso,{recursive:true,force:true});
}
