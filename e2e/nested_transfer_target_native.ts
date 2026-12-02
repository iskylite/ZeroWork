/** Real double SSH PTYs, explicit local commands and connected-host protection.
 * Usage: ZW_TEST_PYTHON=<paramiko-python> node e2e/nested_transfer_target_native.ts <build-prefix> <output-dir>
 */
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdir,mkdtemp,open,readFile,writeFile,rm} from 'node:fs/promises';
import {join,resolve} from 'node:path';

const prefix=resolve(process.argv[2]),out=resolve(process.argv[3]);
await mkdir(out,{recursive:false});
const iso=await mkdtemp('/private/tmp/zw-nested-transfer-');
await Promise.all([mkdir(join(iso,'data')),mkdir(join(iso,'rpc'))]);
process.env.ZENIT_E2E_FILE_RPC_DIR=join(iso,'rpc');
const h=await import(join(prefix,'share/zenit/harness/client.ts'));
const python=process.env.ZW_TEST_PYTHON??'python3';
const peerLog=await open(join(out,'peer.log'),'w');
const peer=spawn(python,['e2e/ssh_nested_shell_peer.py','--out',join(iso,'peer'),'--nested-ssh'],{stdio:['ignore',peerLog.fd,peerLog.fd]});
const peerEnded=new Promise(r=>peer.once('close',r));
let app:any,appEnded:any,appLog:any;
const report:any={status:'running',checks:[],captures:[],scope:'Isolated loopback SSH and synthetic native Harness; no real user hosts or data.'};
const flat=(n:any):any[]=>Array.isArray(n)?n.flatMap(flat):n?[n,...(n.children??[]).flatMap(flat)]:[];
const text=(n:any)=>flat(n).map((v:any)=>v.text??'').join('');
const shown=(n:any)=>n&&n.visible!==false&&!n.hidden&&(n.effective_opacity??1)>0&&n.rect?.w>0&&n.rect?.h>0;
const visible=(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,15000);
const click=async(id:string)=>{const n=await visible(id);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok)};
const state=async()=>JSON.parse(await readFile(join(iso,'peer','state.json'),'utf8'));
const command=async(value:string)=>{await click('terminal.surface');assert((await h.type_(value)).ok);assert((await h.key('return')).ok)};
const palette=async()=>{await click('terminal.surface');assert((await h.key('p',{cmd:true,shift:true})).ok);await visible('terminal.commands')};
const builtin=async(value:string)=>{await palette();assert((await h.type_(value)).ok);assert((await h.key('return')).ok)};
const hint=(value:string)=>h.waitFor(async()=>(await h.query('terminal.command.output')).find((n:any)=>shown(n)&&text(n).includes(value))??null,20000);
const capture=async(name:string)=>{await h.mouseMove(5,5);assert((await h.screenshot(join(out,name+'.png'))).ok);const nodes:any={};for(const id of ['terminal.surface','terminal.commands','terminal.command.record','terminal.command.output'])nodes[id]=await h.query(id);await writeFile(join(out,name+'.json'),JSON.stringify(nodes,null,2));report.captures.push(name)};
try{
 const ready=await h.waitFor(async()=>{try{return JSON.parse(await readFile(join(iso,'peer','ready.json'),'utf8'))}catch{return null}},15000);
 await writeFile(join(iso,'data','config.toml'),'[meta]\nconfig_revision=1\n[ui]\ntheme="dark"\n[ssh]\nauto_reconnect=false\nauto_shell_integration=true\n');
 await writeFile(join(iso,'data','hosts.toml'),`[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="ssh"\nauth_mode="password"\noptions={strict_host_key=true}\nname="Nested transfer fixture"\nhost="127.0.0.1"\nport=${ready.port}\nuser="${ready.user}"\nauth={password="${ready.password}"}\n`);
 appLog=await open(join(out,'app.log'),'w');
 app=spawn(join(prefix,'bin/zerowork'),[],{env:{...process.env,ZEROWORK_DATA_DIR:join(iso,'data'),ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',appLog.fd,appLog.fd]});
 appEnded=new Promise(r=>app.once('close',r));await h.waitForServerReady(60000);await h.resizeWindow(1280,800);
 const row=await visible('sidebar.host');await h.mouseMove(row.rect.x+row.rect.w-18,row.rect.y+row.rect.h/2);await click('sidebar.host.connect');
 await h.waitFor(async()=>{const modal=(await h.query('plugin.challenge.modal')).find(shown);if(modal){if(flat(modal).some((n:any)=>n.test_id==='plugin.challenge.choice.1'&&shown(n)))await click('plugin.challenge.choice.1');else if(flat(modal).some((n:any)=>n.test_id==='plugin.challenge.secret'&&shown(n))){await click('plugin.challenge.secret');await h.type_(ready.password);await click('plugin.challenge.submit')}}try{return (await state()).contexts.length===1||null}catch{return null}},30000);
 await builtin('shell');await hint('已接入层级 1');
 await command(`ssh -i "$HOME/nested-test-key" -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o IdentitiesOnly=yes -p ${ready.port} shell-fixture@127.0.0.1`);
 await h.waitFor(async()=>{try{return (await state()).shell_channels===2||null}catch{return null}},15000);await h.sleep(350);
 await palette();await capture('01-nested-explicit-palette');await h.key('escape');
 report.checks.push('Two real SSH PTY shells are open; Cmd+Shift+P opens the local builtin palette before inner-shell attachment.');
 await builtin('dl /tmp/inner-only-file');await hint('传输仍绑定原 SSH 主机');await capture('02-nested-download-protected');
 report.checks.push('Unattached nested SSH @dl fails locally with connected-host explanation and executable @new / connection-route guidance.');
 await builtin('shell attach');await h.waitFor(async()=>{try{return (await state()).contexts.length===2||null}catch{return null}},25000);await hint('当前 Shell 已就绪');
 await builtin('up');await hint('不切换文件传输目标');await capture('03-attached-upload-protected');
 await palette();await h.type_('dl /tmp/');await h.key('right');await h.key('tab');await hint('连接路径');await h.key('escape');
 const current=await state();assert.equal(current.errors.length,0,JSON.stringify(current.errors));
 report.checks.push('Attached nested Shell @up and @dl Tab do not open SFTP/exec channels on the parent; peer reports no forbidden subsystem/exec request.');
 await command('exit');await h.sleep(250);await builtin('shell');await hint('已接入层级 1');await capture('04-parent-restored');
 report.checks.push('Exiting inner SSH restores the attached parent Shell.');
 await command('exit');await h.sleep(300);
 report.status='passed';
}catch(e){report.status='failed';report.error=String(e);process.exitCode=1;await capture('failure').catch(()=>{})}
finally{
 if(app&&app.exitCode===null){app.kill('SIGTERM');await Promise.race([appEnded,h.sleep(3000)]);if(app.exitCode===null&&app.signalCode===null){app.kill('SIGKILL');await appEnded}}if(appLog)await appLog.close();
 peer.kill('SIGTERM');await peerEnded;await peerLog.close();await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));console.log(JSON.stringify(report));await rm(iso,{recursive:true,force:true});
}
