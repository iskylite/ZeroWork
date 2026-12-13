/** Targeted V3 AI shell, draft, model information and compact native evidence. */
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {mkdtemp,mkdir,writeFile,open,realpath} from 'node:fs/promises';
import {join,resolve} from 'node:path';
const prefix=process.env.ZW_AI_TEST_PREFIX??'/tmp/zw-v3-ai-prefix';
const h=await import(join(prefix,'share/zenit/harness/client.ts'));
const out=resolve(process.argv[2]??'/tmp/zw-v3-ai-evidence');await mkdir(out,{recursive:true});
const server=createServer((req,res)=>{res.writeHead(200,{'content-type':'application/json'});res.end(JSON.stringify({data:[{id:'v3-model',context_window:200000}]}));});
await new Promise<void>(r=>server.listen(0,'127.0.0.1',r));const port=(server.address() as any).port;
const iso=await realpath(await mkdtemp('/tmp/zw-ai-v3-')),data=join(iso,'data'),rpc=join(iso,'rpc');await mkdir(data);await mkdir(rpc);
await writeFile(join(data,'config.toml'),`[meta]\nconfig_revision=1\n[ui]\ntheme="${process.env.ZW_AI_THEME??'dark'}"\nfont_family="Menlo"\nfont_size=14\n[ai]\ndefault_provider="fixture"\npermission_mode="confirm"\n[[ai.providers]]\nid="fixture"\nkind="openai_compat"\nendpoint="http://127.0.0.1:${port}/v1/chat/completions"\nenabled=true\n[[ai.providers.models]]\nname="v3-model"\ncontext_window=200000\ndefault=true\nreasoning=true\nvision=true\n[[ai.providers.models]]\nname="v3-text-model"\ncontext_window=64000\nreasoning=false\nvision=false\n`);
process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
const log=await open(join(out,'app.log'),'w');
const app=spawn(join(prefix,'bin/zerowork'),[],{env:{...process.env,ZEROWORK_DATA_DIR:data,ZEROWORK_AUTOCONNECT:'0',ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',log.fd,log.fd]});
const shown=(n:any)=>n&&n.hidden!==true&&n.visible!==false&&(n.effective_opacity??1)>0&&n.rect?.w>0&&n.rect?.h>0;
const flat=(n:any):any[]=>n?[n,...(n.children??[]).flatMap(flat)]:[];
const visible=async(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,15000);
const click=async(id:string)=>{report.lastAction=id;await visible(id);await h.waitFor(async()=>{const result=await h.clickTestId(id);if(!result.ok){report.clickFailure={id,result,nodes:await h.query(id)};}return result.ok||null},12000)};
const cap=async(name:string)=>{await h.sleep(160);assert((await h.screenshot(join(out,name+'.png'))).ok);await writeFile(join(out,name+'.json'),JSON.stringify(await h.query('ai.panel'),null,2));};
const edge=async(name:string,_expectedX:number)=>{
 const n=await visible('ai.strip'),lip=await visible('ai.strip.lip');
 assert.equal(n.rect.w,120);assert.equal(n.rect.h,6);
 assert.equal(lip.rect.w,84);assert.equal(lip.rect.h,6);
 assert.equal(lip.rect.x,n.rect.x+18);assert.equal(lip.rect.y,n.rect.y);
 const dots=await Promise.all([0,1,2,3,4].map(i=>visible('ai.strip.dot.'+i)));
 for(const [i,d] of dots.entries()){
  assert.equal(d.rect.w,3);assert.equal(d.rect.h,3);
  assert(Math.abs(d.rect.x+1.5-(lip.rect.x+26+i*8))<=0.5);
 }
 await h.screenshot(join(out,name+'.png'));
 await writeFile(join(out,name+'.json'),JSON.stringify({entry:n.rect,lip:lip.rect,dots:dots.map(d=>d.rect)},null,2));
};
const report:any={checks:[],status:'running',isolatedData:iso};
try{
 await h.waitForServerReady(60000);await h.resizeWindow(1440,900);await click('workspace.empty.local');await visible('terminal.surface');await edge('00-edge-standard',785);await click('ai.strip');
 let panel=await visible('ai.panel');assert.equal(panel.rect.w,600);assert.equal(panel.rect.h,456);const send=await visible('ai.send');assert.equal(send.rect.w,28);assert.equal(send.rect.h,28);const starter=await visible('ai.empty.summarize');assert.equal(starter.rect.w,277);const recent=await visible('ai.empty.recent');assert.equal(recent.rect.h,34);assert.equal(recent.rect.w,570);await click('ai.empty.recent');await visible('ai.sessions.menu');await click('ai.sessions.close');await cap('01-welcome');report.checks.push('Native panel 600×456 at 1440×900');
 await click('ai.prompt');await h.type_('V3 retained draft');await click('ai.session.new');await h.waitFor(async()=>(await h.inputState('ai.prompt')).buffer==='V3 retained draft'||null,5000);await click('ai.sessions');await visible('ai.sessions.menu');await cap('02-sessions');await writeFile(join(out,'sessions-menu.json'),JSON.stringify(await h.query('ai.sessions.menu'),null,2));
 const sessionMenu=await visible('ai.sessions.menu');assert(sessionMenu.rect.w>500);assert((await visible('ai.session.row.1')).rect.h===30);const rows=flat(sessionMenu);const jump=rows.find((n:any)=>/^ai.session.jump.1$/.test(n.test_id??''));assert(jump);await click(jump.test_id);await visible('ai.prompt');assert.equal((await h.inputState('ai.prompt')).buffer,'V3 retained draft');await cap('03-restored-draft');report.checks.push('New session, list and prior draft restore clicked');
 await click('ai.composer.model');await visible('ai.model.list');await click('ai.model.provider');await h.waitFor(async()=>!(await h.query('ai.model.option')).some(shown)||null,5000);await click('ai.model.provider');await visible('ai.model.option');report.checks.push('Provider groups collapse and expand through native buttons');await h.waitFor(async()=>(await h.query('ai.model.context')).filter(shown)[0]?.text==='200k'||null,10000);const contexts=(await h.query('ai.model.context')).filter(shown);assert.equal(contexts[0].text,'200k');assert(contexts[0].rect.w>=24);const track=await visible('ai.effort.slider.track');const markers=(await h.query('ai.effort.marker')).filter(shown);assert.equal(markers.length,3);assert(Math.abs(markers[0].rect.x+2-track.rect.x)<1);assert(Math.abs(markers[2].rect.x+2-track.rect.x-track.rect.w)<1);const model=await visible('ai.model.option');await h.mouseMove(model.rect.x+model.rect.w/2,model.rect.y+model.rect.h/2);assert.equal((await visible('ai.model.details')).rect.w,284);await cap('04-model-details');await writeFile(join(out,'model-menu.json'),JSON.stringify(await h.query('ai.model.menu'),null,2));await writeFile(join(out,'model-details.json'),JSON.stringify(await h.query('ai.model.details'),null,2));report.checks.push('Configured model details visible on row hover');
 await h.mouseMove(20,300);await h.sleep(1500); // Let asynchronous model discovery publish its revision before the pointer gesture.
 if(!(await h.query('ai.model.menu')).some(shown))await click('ai.composer.model');await h.sleep(300);const effortTrack=await visible('ai.effort.slider.track');assert((await h.clickAt(effortTrack.rect.x+effortTrack.rect.w-2,effortTrack.rect.y+effortTrack.rect.h/2)).ok);await visible('ai.model.menu');await h.waitFor(async()=>flat(await visible('ai.composer.model')).some((n:any)=>shown(n)&&n.text==='高')||null,5000);await visible('ai.model.menu');await h.key('escape');await h.waitFor(async()=>!(await h.query('ai.model.menu')).some(shown)||null,5000);await h.sleep(180);await click('ai.composer.permission');await visible('ai.permission.menu');await click('ai.permission.auto');await h.waitFor(async()=>flat(await visible('ai.composer.permission')).some((n:any)=>shown(n)&&n.text==='自动执行')||null,5000);await click('ai.composer.permission');await click('ai.permission.confirm');await h.waitFor(async()=>flat(await visible('ai.composer.permission')).some((n:any)=>shown(n)&&n.text==='确认后执行')||null,5000);await click('ai.composer.usage');await visible('ai.usage.menu');await visible('ai.usage.summary');await cap('04b-usage');await h.key('escape');report.checks.push('Native pointer click on the 3px reasoning track updates High and keeps the model menu open; permission switches and restores Confirm; usage details open');
 await h.key('escape');await click('ai.collapse');await click('ai.strip');await visible('ai.prompt');report.checks.push('Collapse and reopen preserve assistant');

 await h.resizeWindow(860,480);await click('ai.collapse');await edge('00-edge-compact',407);await h.mouseMove(457,70);await h.sleep(120);await h.screenshot(join(out,'00-edge-compact-hover.png'));await click('ai.strip');await h.waitFor(async()=>!(await h.query('ai.model.details')).some(shown)||null,5000);await cap('05-compact');panel=await visible('ai.panel');assert(panel.rect.x>=0);const input=await visible('ai.prompt');assert(input.rect.h>=46);assert(panel.rect.x>=0&&panel.rect.y>=0&&panel.rect.x+panel.rect.w<=860&&panel.rect.y+panel.rect.h<=480);await click('ai.close');await visible('ai.session.close.confirmation');await cap('06-close-confirm');await click('ai.session.close.cancel');report.checks.push('860×480 panel, composer minimum46 and close cancellation');
 await click('ai.collapse');await h.resizeWindow(1440,900);await click('toolbar.new_session');await click('session.menu.local');await visible('terminal.surface');await click('ai.strip');await click('ai.empty.recent');await visible('ai.sessions.menu');await visible('ai.session.jump.1');await cap('07-global-owner-history');report.checks.push('Recent opens the shared list; creating a second terminal retains the first owner conversation in the global list');
 await click('ai.sessions.close');await click('ai.composer.model');const textModel=(await h.query('ai.model.option')).find((n:any)=>shown(n)&&flat(n).some(c=>c.text==='v3-text-model'));assert(textModel);assert((await h.clickAt(textModel.rect.x+textModel.rect.w/2,textModel.rect.y+textModel.rect.h/2)).ok);await h.waitFor(async()=>flat(await visible('ai.composer.model')).some((n:any)=>shown(n)&&n.text==='v3-text-model')||null,5000);await visible('ai.composer.model.text');assert(!flat(await visible('ai.composer.model')).some((n:any)=>shown(n)&&n.text==='不支持推理'));await cap('08-text-model');report.checks.push('Selecting a configured text-only model shows its modality icon and omits an unsupported reasoning chip');
 report.status='passed';
}catch(e){report.status='failed';report.error=String(e);await cap('failure').catch(()=>{});process.exitCode=1;}
finally{server.closeAllConnections();await new Promise<void>(r=>server.close(()=>r()));app.kill('SIGTERM');if(app.exitCode===null&&app.signalCode===null)await new Promise(r=>app.once('close',r));report.processExit={code:app.exitCode,signal:app.signalCode};await log.close();await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));}
console.log(JSON.stringify(report));
