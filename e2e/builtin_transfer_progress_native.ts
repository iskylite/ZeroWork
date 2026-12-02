/** Actual SSH/SFTP command receipt. A CUA driver confirms the native folder
 * chooser identified by stage.txt. Every file, peer and app belongs to this run. */
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdtemp,mkdir,open,readFile,writeFile,copyFile,rm,realpath} from 'node:fs/promises';
import {dirname,join,resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {createHash} from 'node:crypto';
const binary=resolve(process.argv[2]),out=resolve(process.argv[3]);await mkdir(out,{recursive:false});
const h=await import(pathToFileURL(resolve(dirname(binary),'../share/zenit/harness/client.ts')).href);
const iso=await realpath(await mkdtemp('/tmp/zw-builtin-transfer-')),data=join(iso,'data'),rpc=join(iso,'rpc'),downloads=join(out,'downloads'),remote=join(out,'remote');
await Promise.all([mkdir(data),mkdir(rpc),mkdir(downloads)]);
const peerLog=await open(join(out,'peer.log'),'w'),log=await open(join(out,'app.log'),'w');
const peer=spawn(process.env.ZW_TEST_PYTHON??'python3',['e2e/builtin_records_ssh_peer.py','--out',join(out,'peer'),'--sftp-root',remote],{stdio:['ignore',peerLog.fd,peerLog.fd]});
const peerEnd=new Promise(r=>peer.once('close',r));
let app:any,appEnd:Promise<any>;
const report:any={passed:false,checks:[],captures:[]};
const shown=(n:any)=>n?.rect?.w>0&&n.rect.h>0&&n.hidden!==true&&n.visible!==false&&(n.effective_opacity??1)>0;
const text=(n:any):string=>shown(n)?(n.text??'')+(n.children??[]).map(text).join(''):'';
const visible=(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,15000);
async function outputs(){return (await h.query('terminal.command.output')).filter(shown).map(text).join('\n')}
async function click(id:string){const n=await visible(id);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok)}
async function capture(name:string){assert((await h.screenshot(join(out,name+'.png'))).ok);const nodes:any={};for(const id of ['terminal.command.record','terminal.command.output','terminal.command.state','transfer.task.status','transfer.task.eta'])nodes[id]=await h.query(id);await writeFile(join(out,name+'.json'),JSON.stringify(nodes,null,2));report.captures.push(name)}
try{
 const ready=await h.waitFor(async()=>{try{return JSON.parse(await readFile(join(out,'peer','ready.json'),'utf8'))}catch{return null}},15000);
 const payload=Buffer.alloc(4*1024*1024);for(let i=0;i<payload.length;i++)payload[i]=(i*29+17)%251;
 await writeFile(join(remote,'payload.bin'),payload);
 await writeFile(join(data,'known_hosts'),ready.known_host);
 await writeFile(join(data,'hosts.toml'),`[registry]\nschema_version=2\nrevision=1\nnext_connection_id=2\nnext_group_id=1\n[[hosts]]\nconnection_id=1\nrevision=1\nprotocol="ssh"\nauth_mode="password"\noptions={strict_host_key=true}\nname="Owned transfer progress"\nhost="127.0.0.1"\nport=${ready.port}\nuser="${ready.user}"\nauth={password="${ready.password}"}\n`);
 await writeFile(join(data,'config.toml'),`[ui]\ntheme="dark"\n[ssh]\nauto_shell_integration=false\n[transfer]\ndedicated_connection=false\nshared_pacing_kbps=256\nverify_md5=false\ndownload_dir="${downloads}"\n`);
 const bundle=join(out,'Transfer-Progress-Check.app'),mac=join(bundle,'Contents','MacOS');await mkdir(mac,{recursive:true});
 await writeFile(join(bundle,'Contents','Info.plist'),`<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>zerowork</string><key>CFBundleIdentifier</key><string>local.zerowork.progress.${process.pid}</string><key>CFBundleName</key><string>Transfer Progress Check ${process.pid}</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>`);
 await copyFile(binary,join(mac,'zerowork'));for(const name of ['zw_ipc.so','zw_execution.so','zw_execution_guard','zw_secret_consume.so'])await copyFile(join(dirname(binary),name),join(mac,name));
 process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
 app=spawn(join(mac,'zerowork'),[],{env:{...process.env,ZENIT_E2E_FILE_RPC_DIR:rpc,ZEROWORK_DATA_DIR:data,ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'0',ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',log.fd,log.fd]});appEnd=new Promise(r=>app.once('close',r));
 Object.assign(report,{pid:app.pid,bundle,rpc,downloads,binary_sha256:createHash('sha256').update(await readFile(binary)).digest('hex')});
 await writeFile(join(out,'session.json'),JSON.stringify(report,null,2));
 await h.waitForServerReady();assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid),app.pid);await h.resizeWindow(1280,820);
 const host=await visible('sidebar.host');await h.mouseMove(host.rect.x+host.rect.w-18,host.rect.y+host.rect.h/2);await click('sidebar.host.connect');await h.waitFor(async()=>(await h.query('workspace.pane')).some(n=>text(n).includes('sshrecords'))||null,30000);await h.sleep(500);await click('terminal.surface');
 assert((await h.type_('@dl "'+join(remote,'payload.bin')+'"')).ok);assert((await h.key('return')).ok);
 await writeFile(join(out,'stage.txt'),'choose-download-folder');console.log('NATIVE_FOLDER_CHOOSER '+bundle);
 const first=await h.waitFor(async()=>{const value=await outputs();return /(传输中|读取源文件)/.test(value)&&/\d+%/.test(value)&&/\/s/.test(value)&&/剩余/.test(value)?value:null},120000);
 assert(!(await h.query('terminal.command.state')).filter(shown).some(n=>text(n)==='✓'),'In-flight receipt has no success checkmark');
 await capture('01-live-command');
 const second=await h.waitFor(async()=>{const value=await outputs();return value!==first&&/(传输中|读取源文件)/.test(value)&&/\d+%/.test(value)?value:null},10000);
 assert.notEqual(second,first);report.checks.push('Same @dl receipt changes progress, percentage, speed and remaining time while pending, without a success checkmark');
 await h.waitFor(async()=>{try{return createHash('sha256').update(await readFile(join(downloads,'payload.bin'))).digest('hex')===createHash('sha256').update(payload).digest('hex')||null}catch{return null}},60000);
 await h.waitFor(async()=>{const value=await outputs();return value.includes('已完成')&&value.includes('100%')||null},10000);
 await capture('02-completed-command');
 assert((await h.query('terminal.command.state')).filter(shown).some(n=>text(n)==='✓'),'Only the completed receipt shows a success checkmark');
 assert.equal((await h.query('terminal.command.record')).filter(shown).length,1,'Progress updates retain the original command record');
 report.checks.push('Actual SFTP file SHA-256 matches; the original command becomes completed 100% and gets a checkmark only after completion');
 report.passed=true;
}catch(error){report.error=error instanceof Error?error.stack:String(error);process.exitCode=1;if(app)await capture('failure').catch(()=>{})}
finally{if(app&&app.exitCode===null&&app.signalCode===null)app.kill('SIGTERM');if(appEnd)await appEnd;if(peer.exitCode===null&&peer.signalCode===null)peer.kill('SIGTERM');await peerEnd;await log.close();await peerLog.close();await rm(iso,{recursive:true,force:true});if(report.bundle)await rm(report.bundle,{recursive:true,force:true});await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));console.log(JSON.stringify(report))}
