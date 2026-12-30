/** Auto-check notification, auto-download setting + notifications, and restart-to-apply E2E.
 * Uses real signed app bundles, real Ed25519 manifest, real NSURLSession streaming, and real helper. */
import assert from 'node:assert/strict';
import {spawn,execFileSync} from 'node:child_process';
import {mkdtemp,mkdir,copyFile,writeFile,readFile,open,rm,realpath} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {createHash} from 'node:crypto';

const build=resolve(process.argv[2]??'zig-out'),out=resolve(process.argv[3]??'/tmp/zw-auto-update-e2e');
await mkdir(out,{recursive:true});
const h=await import(pathToFileURL(join(build,'share/zenit/harness/client.ts')).href);
const base=await realpath(await mkdtemp('/tmp/zw-auto-update-')),data=join(base,'data'),rpc=join(base,'rpc'),target=join(base,'ZeroWork.app'),candidate=join(base,'candidate/ZeroWork.app');
await Promise.all([data,rpc].map(p=>mkdir(p,{recursive:true})));
const identity=execFileSync('python3',['scripts/macos_signing.py','identity'],{encoding:'utf8'}).trim();
const run=(command:string,args:string[])=>execFileSync(command,args,{encoding:'utf8',stdio:['ignore','pipe','pipe']});
const parts=['zw_ipc.so','zw_execution.so','zw_secret_consume.so','zw_execution_guard'];

async function bundle(path:string,version:string,marker:string){
 const mac=join(path,'Contents/MacOS'),helpers=join(path,'Contents/Helpers'),resources=join(path,'Contents/Resources');
 await Promise.all([mac,helpers,resources].map(p=>mkdir(p,{recursive:true})));
 await copyFile(join(build,'bin/zerowork'),join(mac,'ZeroWork'));
 for(const name of parts){await copyFile(join(build,'bin',name),join(mac,name));run('codesign',['--force','--sign',identity,join(mac,name)]);}
 await copyFile(join(build,'bin/ZeroWorkUpdater'),join(helpers,'ZeroWorkUpdater'));
 run('codesign',['--force','--sign',identity,'--identifier','com.zerowork.updater',join(helpers,'ZeroWorkUpdater')]);
 await writeFile(join(resources,'update-test-marker.txt'),marker);
 await copyFile('assets/macos/AppIcon.icns',join(resources,'AppIcon.icns'));
 await writeFile(join(path,'Contents/Info.plist'),`<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.zerowork.app</string><key>CFBundleName</key><string>ZeroWork Auto Update</string><key>CFBundleIconFile</key><string>AppIcon</string><key>CFBundleExecutable</key><string>ZeroWork</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>${version.split('-')[0]}</string><key>CFBundleVersion</key><string>${version}</string><key>ZeroWorkReleaseVersion</key><string>${version}</string><key>LSMinimumSystemVersion</key><string>13.0</string></dict></plist>`);
 run('codesign',['--force','--sign',identity,'--identifier','com.zerowork.app',path]);
 run('codesign',['--verify','--deep','--strict',path]);
}

await bundle(target,'0.3.0-rc1','OLD_SIGNED_APP');
await bundle(candidate,'0.3.1','NEW_SIGNED_APP');
const archive=join(base,'ZeroWork-0.3.1-arm64.zip'),envelope=join(base,'update.json');
run('ditto',['-c','-k','--keepParent','--norsrc','--noextattr',candidate,archive]);
run('python3',['scripts/update_manifest.py','manifest',archive,'--version','0.3.1','--output',envelope]);
run('python3',['scripts/update_manifest.py','verify',archive,envelope]);

await writeFile(join(data,'config.toml'),'[updates]\nauto_check = true\nauto_download = false\n');
const digest=createHash('sha256').update(target+'\n'+data).digest('hex').slice(0,32);
const root=join(process.env.HOME!,'Library/Application Support/com.zerowork.updater',digest);
await mkdir(root,{recursive:true,mode:0o700});
await writeFile(join(root,'check.json'),JSON.stringify({time:Date.now()/1000}));

const shown=(n:any)=>n&&n.visible!==false&&(n.effective_opacity??1)>0&&n.rect.w>0&&n.rect.h>0;
const flat=(nodes:any[]):any[]=>nodes.flatMap(n=>[n,...flat(n.children??[])]);
const text=async(id:string)=>flat(await h.query(id)).map(n=>n.text??'').join(' ');
const nodeText=(n:any)=>flat([n]).map(x=>x.text??'').join(' ');
const visible=async(id:string)=>h.waitFor(async()=> (await h.query(id)).find(shown)||null,15000);
const click=async(id:string)=>{await visible(id);assert((await h.clickTestId(id)).ok,id);};
const route=(action='snapshot',extra={})=>h.request('POST','/zerowork/update',{action,...extra}) as Promise<any>;

let app:any=null,ended:Promise<any>=Promise.resolve(),log:any=null,restarted:any=null,txn:string|undefined;
const report:any={status:'running',checks:[]};
async function transaction(){const active=JSON.parse(await readFile(join(root,'active.json'),'utf8').catch(()=>'null'));if(active?.transaction)txn=active.transaction;return txn?JSON.parse(await readFile(join(txn,'record.json'),'utf8').catch(()=>'null')):null;}

async function launch(logName:string){
 process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
 log=await open(join(out,logName),'w');
 app=spawn(join(target,'Contents/MacOS/ZeroWork'),[],{env:{...process.env,ZEROWORK_DATA_DIR:data,ZENIT_E2E_FILE_RPC_DIR:rpc,ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1',ZEROWORK_AUTOCONNECT:'0',ZW_UPDATE_HEADLESS:'1',OPENAI_API_KEY:'',ANTHROPIC_API_KEY:''},stdio:['ignore',log.fd,log.fd]});
 ended=new Promise<any>(done=>app.once('close',(code:any,signal:any)=>done({code,signal})));
 await h.waitForServerReady();
 await h.resizeWindow(1100,800);
}

try{
 // 1. Auto-check finds new version and prompts user via notification toast + unread badge.
 await launch('app-phase1.log');
 await route('fixture_feed',{envelope,archive});
 await route('expire_check');
 await h.waitFor(async()=> (await route()).update_state===2||null,15000);
 const availToast=await h.waitFor(async()=>{const n=(await h.query('notifications.toast.0')).find(shown);return n&&nodeText(n).includes('发现新版本 0.3.1')?n:null;},10000);
 assert(nodeText(availToast).includes('查看更新'));
 await visible('notifications.unread');
 await click('notifications.action');
 await visible('settings.updates.inline_state');
 assert(!(await h.query('update.modal')).some(shown));
 assert((await text('settings.updates.inline_state')).includes('发现新版本'));
 assert((await text('settings.updates.badge')).includes('新版本'));
 assert((await text('settings.updates.open')).includes('下载更新'));
 report.checks.push('Auto-check discovers 0.3.1 in background, shows notification toast + unread badge, and clicking action opens General Settings inline update state');

 // 2. Enable auto_download in Settings -> triggers auto-download -> notifies ready to restart.
 await click('settings.nav.general');
 await visible('settings.updates.mode.download');
 await click('settings.updates.mode.download');
 await click('settings.save');
 await h.waitFor(async()=> (await readFile(join(data,'config.toml'),'utf8')).includes('auto_download = true')||null,10000);
 await click('settings.close');

 // Should observe downloading/ready notifications and settle at state 5.
 const sawDownloadToast=await h.waitFor(async()=>{const n=(await h.query('notifications.toast.0')).find(shown);if(!n)return null;const t=nodeText(n);return (t.includes('正在后台下载 ZeroWork 0.3.1')||t.includes('ZeroWork 0.3.1 已下载完成'))?t:null;},15000);
 assert(sawDownloadToast);
 await h.waitFor(async()=> (await route()).update_state===5||null,30000);
 const readyToast=await h.waitFor(async()=>{const n=(await h.query('notifications.toast.0')).find(shown);return n&&nodeText(n).includes('ZeroWork 0.3.1 已下载完成')?n:null;},15000);
 assert(nodeText(readyToast).includes('重启后生效'));
 assert(nodeText(readyToast).includes('重启并更新'));

 // Verify Settings page reflects ready state.
 await click('toolbar.settings');
 await click('settings.nav.general');
 assert((await text('settings.updates.badge')).includes('校验通过'));
 assert((await text('settings.updates.open')).includes('重启并更新'));
 await click('settings.close');
 report.checks.push('Enabling auto_download triggers background download, shows download/ready notifications, and updates Settings page state');

 // 3. Quit & relaunch manually ("待用户重启APP生效"): cached verified package restores to state 5 and notifies user.
 await h.request('POST','/zerowork/windows',{action:'quit'});
 await h.waitFor(async()=>app.exitCode!==null||null,15000);
 await ended;
 await log.close();
 await rm(join(rpc,'owner.json'),{force:true});

 await launch('app-phase2.log');
 await h.waitFor(async()=> (await route()).update_state===5||null,15000);
 const restoredToast=await h.waitFor(async()=>{const n=(await h.query('notifications.toast.0')).find(shown);return n&&nodeText(n).includes('ZeroWork 0.3.1 已下载完成')?n:null;},15000);
 assert(nodeText(restoredToast).includes('重启并更新'));
 report.checks.push('Relaunching app restores verified 0.3.1 update package from disk without re-downloading and prompts user to restart & apply');

 // 4. Click "重启并更新" -> installs without extra confirm when 0 tasks & 0 drafts, relaunches 0.3.1!
 await click('notifications.action');
 const deadline=Date.now()+90000;
 while(Date.now()<deadline){
  const r=await transaction();
  if(r?.stage==='healthy'){report.record=r;break;}
  if(r&&['cancelled','prepare_failed','aborted_before_replace','incompatible_data','restore_failed','old_restored_verified','readiness_unknown'].includes(r.stage))throw new Error('Update failed: '+JSON.stringify(r));
  await h.sleep(80);
 }
 assert.equal(report.record?.stage,'healthy');
 restarted=await h.waitFor(async()=>{try{const s=await route();return s.pid===report.record.new_pid&&s.app_version==='0.3.1'?s:null;}catch{return null;}},15000);
 await visible('toolbar.settings');
 await click('toolbar.settings');
 await click('settings.nav.general');
 assert((await text('settings.updates.version')).includes('0.3.1'));
 report.checks.push('Clicking restart-to-update notification installs 0.3.1 via ZeroWorkUpdater and relaunches into the new version');
 report.status='passed';
 await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));
 console.log(JSON.stringify(report,null,2));
}catch(error){
 report.status='failed';report.error=String(error);
 await h.screenshot(join(out,'failure.png')).catch(()=>{});
 await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));
 process.exitCode=1;
 console.error(error);
}finally{
 try{if(restarted||app?.exitCode===null){await h.request('POST','/zerowork/windows',{action:'quit'});await h.sleep(300);}}catch{}
 if(app?.exitCode===null){app.kill('SIGTERM');await ended;}
 try{await log?.close();}catch{}
 if(report.status==='passed'){await rm(base,{recursive:true,force:true});await rm(root,{recursive:true,force:true});}
}
