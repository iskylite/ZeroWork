/** Vanta component acceptance: production main app, native Metal and local HTTP/SSE.
 * Only read-only pwd runs through the production Local adapter. No external AI/SSH. */
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn} from 'node:child_process';
import {mkdir,mkdtemp,writeFile,readFile,open,copyFile,rm} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {tmpdir} from 'node:os';
import {createHash} from 'node:crypto';
import {waitForServerReady,waitFor,query,clickTestId,key,type_,resizeWindow,screenshot,sleep,mouseMove,scrollAt} from '../zig-out/share/zenit/harness/client.ts';
const out=resolve(process.argv[2]??'artifacts/vanta-20261022-round6/components'),themes=process.argv[3]?[process.argv[3]]:['dark','light','sauber'];
await mkdir(out,{recursive:true});
const report:any={status:'running',binary_sha256:createHash('sha256').update(await readFile('zig-out/bin/zerowork')).digest('hex'),runs:[],scope:'real isolated native main app; controlled HTTP/SSE; actual readonly Local pwd; synthetic Harness input'};
const shown=(n:any)=>n?.hidden!==true&&n?.visible!==false&&(n?.effective_opacity??1)>0&&n?.rect?.w>0&&n?.rect?.h>0;
const flat=(n:any):any[]=>shown(n)?[n,...(n.children??[]).flatMap(flat)]:[];
const txt=(n:any)=>flat(n).map(x=>x.text??'').join('\n');
const visible=async(id:string)=>waitFor(async()=>(await query(id)).find(shown)??null,20000);
async function click(id:string){await visible(id);assert((await clickTestId(id)).ok,id);}
async function edit(id:string,value:string){await click(id);await key('a',{cmd:true});await type_(value);}
try{for(const theme of themes){
 const dir=join(out,theme);await mkdir(dir,{recursive:true});const iso=await mkdtemp(join(tmpdir(),'zw-vanta-components-')),data=join(iso,'data'),rpc=join(iso,'rpc');await mkdir(data);await mkdir(rpc);
 const run:any={theme,status:'running',checks:[],captures:[],requests:[]};report.runs.push(run);let toolIssued=false;
 const server=createServer(async(req,res)=>{try{let body='';for await(const c of req)body+=c;const request=JSON.parse(body);run.requests.push(request);
  const system=request.messages.find((m:any)=>m.role==='system')?.content??'';assert(system.includes('ZW_CONTEXT_VISIBLE_VANTA'),'Current terminal output is assembled into actual provider request');
  res.writeHead(200,{'Content-Type':'text/event-stream'});const frame=(delta:any)=>res.write('data: '+JSON.stringify({choices:[{index:0,delta}]})+'\n\n');
  if(!toolIssued){toolIssued=true;await sleep(1400);const id=Number(system.match(/assistant_session_id=(\d+)/)?.[1]);assert(id>0);frame({tool_calls:[{index:0,id:'vanta-pwd',type:'function',function:{name:'run_command',arguments:JSON.stringify({session_ids:[id],command:'pwd'})}}]});}
  else{assert(request.messages.some((m:any)=>m.role==='tool'&&String(m.content).includes('succeeded')));frame({content:'# 检查结果\n\n当前目录已读取。**连接正常**。\n\n- 已接入终端上下文\n- 工具结果可展开查看\n\n```sh\npwd\n\nprintf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 printf abcdefghijklmnopqrstuvwxyz0123456789 \necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\necho LINE\n```\n\nVANTA_COMPLETE'});}
  res.end('data: [DONE]\n\n');
 }catch(e){run.server_error=String(e);res.destroy();}});
 await new Promise<void>(done=>server.listen(0,'127.0.0.1',done));const port=(server.address() as any).port;
 await writeFile(join(data,'config.toml'),`[meta]\nconfig_revision=1\n[ui]\ntheme="${theme}"\nfont_family="Menlo"\nfont_size=14\n[ai]\ndefault_provider="vanta-test"\npermission_mode="confirm"\n[[ai.providers]]\nid="vanta-test"\nkind="openai_compat"\nendpoint="http://127.0.0.1:${port}/v1/chat/completions"\napi_key="local-only-fixture"\nenabled=true\n[[ai.providers.models]]\nname="vanta-model"\ncontext_window=8192\ndefault=true\n`);
 const binary=join(dir,'zerowork-frozen');await copyFile('zig-out/bin/zerowork',binary);await copyFile('zig-out/bin/zw_ipc.so',join(dir,'zw_ipc.so'));
 process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;const env={...process.env,ZENIT_E2E_FILE_RPC_DIR:rpc,ZENIT_E2E_ISOLATE_POINTER:'1',ZENIT_E2E_BACKGROUND:'1',ZEROWORK_DATA_DIR:data,ZEROWORK_AUTOCONNECT:'0',ZEROWORK_AI_TOOL_TRACE:'1'};for(const k of ['ZEROWORK_AI_MOCK','ZEROWORK_AI_ENDPOINT','ZEROWORK_AI_MODEL','ZEROWORK_AI_PROVIDER'])delete env[k];
 const log=await open(join(dir,'app.log'),'w'),app=spawn(binary,[],{env,stdio:['ignore',log.fd,log.fd]}),ended=new Promise<void>(done=>app.once('close',()=>done()));
 async function cap(name:string){await sleep(100);assert((await screenshot(join(dir,name+'.png'))).ok);const ids=['ai.panel','ai.strip','ai.strip.lip','ai.strip.dot.0','ai.strip.dot.1','ai.strip.dot.2','ai.tool.results','ai.composer.usage','ai.usage.menu','quick.clear','files.error'];const nodes=Object.fromEntries(await Promise.all(ids.map(async id=>[id,await query(id)])));await writeFile(join(dir,name+'.json'),JSON.stringify(nodes,null,2));run.captures.push(name);}
 try{
  await waitForServerReady();assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid),app.pid);await resizeWindow(1440,900);
  await click('toolbar.quick_connect');await edit('quick.query','no-such-host-vanta');await cap('quick-empty-wide');const clear=await visible('quick.clear');assert.equal(clear.rect.w,24);assert.equal(clear.rect.h,24);assert(!txt(clear).includes('清空搜索'));await resizeWindow(860,480);await cap('quick-empty-compact');await click('quick.clear');await click('quick.close');run.checks.push('Quick empty: icon-only 24px clear remains usable in search; close remains reachable');
  await click('toolbar.transfers');await visible('transfer.empty');await cap('transfer-empty-compact');await key('escape');
  await click('toolbar.settings');await edit('settings.search','font_size');await cap('settings-compact');await key('escape');
  await click('workspace.empty.local');await visible('terminal.surface');await click('terminal.surface');await type_("printf 'ZW_CONTEXT_VISIBLE_VANTA\\n'");await key('enter');await sleep(400);
  await visible('ai.strip');await cap('strip-idle');const lip=await visible('ai.strip.lip');assert.equal(lip.rect.w,56);assert.equal(lip.rect.h,5);const strip=await visible('ai.strip');await mouseMove(strip.rect.x+50,strip.rect.y+2);await visible('ai.prompt');await mouseMove(20,20);run.checks.push('56×5 visible lip inside 100×14 hit target; hover opens assistant');
  await edit('ai.prompt','检查当前目录');await click('ai.send');await waitFor(()=>run.requests.length?true:null,10000);await click('ai.close');await visible('ai.strip');await cap('strip-working');
  await waitFor(async()=>{const content=await readFile(join(dir,'app.log'),'utf8');return content.includes('need_confirm')||null},20000);await cap('strip-approval');await click('ai.strip');await visible('ai.approval');await cap('ai-approval-compact');await click('ai.approval.accept');
  await waitFor(async()=>{const content=await readFile(join(dir,'app.log'),'utf8');return content.includes('tool_feedback')&&run.requests.length>=2||null},20000);
  await waitFor(async()=>txt((await query('ai.panel')).find(shown)).includes('VANTA_COMPLETE')&&!(await query('ai.stop')).some(shown)||null,20000);
  assert(!run.server_error,run.server_error);const result=await visible('ai.tool.results'),card=flat(result).find(n=>/^ai\.tool\.result\./.test(n.test_id??'')&&n.test_id!=='ai.tool.result.disclosure');assert(card,'Retained tool result exists');assert.equal(card.rect.h,32,'Tool result is collapsed by default');run.checks.push('Actual pwd executed once, feedback returned, result card defaults to 32px collapsed');
  await cap('ai-markdown-collapsed-compact');const panel=await visible('ai.panel');await scrollAt(panel.rect.x+panel.rect.w-4,panel.rect.y+140,0,-800);await sleep(250);const codes=await query('ai.message.code.scroll');assert(codes.some(shown),'Bounded code exists');const code=codes.find(shown)!;assert(code.rect.h<=136);const origin={x:code.children[0].rect.x,y:code.children[0].rect.y};await scrollAt(code.rect.x+code.rect.w-16,code.rect.y+48,-800,0);await sleep(300);await cap('ai-code-horizontal');await scrollAt(code.rect.x+20,code.rect.y+48,0,-80);await sleep(180);const moved=await visible('ai.message.code.scroll');assert(moved.children[0].rect.x<origin.x,'Code actually scrolls horizontally');assert(moved.children[0].rect.y<origin.y,'Code actually scrolls vertically');await scrollAt(code.rect.x+code.rect.w-16,code.rect.y+48,800,0);await sleep(180);await cap('ai-code-scrolled');await scrollAt(panel.rect.x+panel.rect.w-4,panel.rect.y+140,0,1200);await sleep(250);await click('ai.tool.result.disclosure');await cap('ai-tool-expanded-compact');const expandedPanel=await visible('ai.panel');await scrollAt(expandedPanel.rect.x+expandedPanel.rect.w-4,expandedPanel.rect.y+140,0,-800);await sleep(200);const detail=await visible('ai.tool.result.details');await scrollAt(detail.rect.x+40,detail.rect.y+detail.rect.h-18,0,-60);await sleep(180);await cap('ai-tool-output-bottom');await scrollAt(expandedPanel.rect.x+expandedPanel.rect.w-4,expandedPanel.rect.y+140,0,1200);await sleep(200);const output=await visible('ai.tool.result.stdout_scroll');assert(output.rect.y+output.rect.h>detail.rect.y);await click('ai.tool.result.disclosure');
  await click('ai.composer.usage');const usage=await visible('ai.usage.menu');assert(txt(usage).includes('~'));assert(txt(usage).includes('系统提示词'));assert(!txt(await visible('ai.composer.usage')).includes('—'));await cap('ai-context-compact');await key('escape');
  await resizeWindow(1440,900);await cap('ai-markdown-wide');await click('ai.close');await cap('strip-success');
  const events=(await readFile(join(dir,'app.log'),'utf8')).split('\n').flatMap(l=>{const i=l.indexOf('AI_TOOL_TRACE ');try{return i<0?[]:[JSON.parse(l.slice(i+14))]}catch{return[]}});assert.equal(events.filter(e=>e.event==='exec_started').length,1);run.checks.push('Wire request contains terminal sentinel; context breakdown shows estimated counts; Markdown headings/list/code render; no duplicate execution');run.status='passed';
 }catch(e){run.status='failed';run.error=String(e);await cap('failure').catch(()=>{});throw e;}
 finally{app.kill('SIGTERM');await Promise.race([ended,sleep(2000)]);if(app.exitCode===null&&app.signalCode===null){app.kill('SIGKILL');await ended;}await log.close();await new Promise<void>(done=>server.close(()=>done()));await rm(iso,{recursive:true,force:true});}
}report.status='passed';}catch(e){report.status='failed';report.error=String(e);process.exitCode=1;}
await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));console.log(report.status+': '+join(out,'report.json'));
