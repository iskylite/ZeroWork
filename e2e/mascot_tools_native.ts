/** A real, isolated app window: the pointer moves through trigger, gap and panel. */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, open, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';

const prefix = resolve(process.env.ZW_AI_TEST_PREFIX ?? 'zig-out');
const h = await import(join(prefix, 'share/zenit/harness/client.ts'));
const root = await realpath(await mkdtemp('/tmp/zw-native-mascot-'));
const data = join(root, 'data'), rpc = join(root, 'rpc');
await mkdir(data); await mkdir(rpc);
await mkdir(join(data, 'credentials'), {mode:0o700});
await writeFile(join(data, 'credentials', '.local-storage'), '1', {mode:0o600});
await writeFile(join(root,'.zshrc'),"bindkey -e\nPS1='workspace%# '\n");
const left = process.argv.includes('--light');
const [w,hgt] = left ? [860,480] : [1440,900];
await writeFile(join(data,'config.toml'), `[meta]\nconfig_revision=1\n[ui]\ntheme="${left?'reference-light':'dark'}"\nmascot_anchor_x=${left?'0.0':'1.0'}\nmascot_anchor_y=${left?'0.0':'1.0'}\n`);
process.env.ZENIT_E2E_FILE_RPC_DIR = rpc;
const log = await open(join(root, 'app.log'),'w');
const app = spawn(join(prefix,'bin/zerowork'),[],{env:{...process.env, ZDOTDIR:root, ZEROWORK_DATA_DIR:data, OPENAI_API_KEY:'', ANTHROPIC_API_KEY:'', ZEROWORK_AUTOCONNECT:'0', ZENIT_E2E_BACKGROUND:'1', ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',log.fd,log.fd]});
const exited = once(app,'close');
const shown = (n:any) => n && !n.hidden && n.visible !== false && (n.effective_opacity ?? n.opacity ?? 1) > 0.01 && n.rect.w > 0 && n.rect.h > 0;
const nodes = async (id:string) => (await h.query(id)).filter(shown);
let step = '';
const visible = async (id:string) => h.waitFor(async()=> (await nodes(id))[0] ?? null,3500);
const hidden = async (id:string) => h.waitFor(async()=> !(await nodes(id)).length || null,3500);
const rect = async (id:string) => (await visible(id)).rect;
const center = (r:any):[number,number] => [r.x+r.w/2,r.y+r.h/2];
const hover = async (id:string) => { const [x,y] = center(await rect(id)); assert((await h.mouseMove(x,y)).ok); };
const pause = (ms:number) => h.sleep(ms);
const expectAnchor = async (r:any) => { const items = await nodes('workspace.mascot.body'); assert.equal(items.length,1); for(const k of ['x','y','w','h']) assert(Math.abs(items[0].rect[k]-r[k])<1,'mascot anchor: '+k); };
const outside = async () => h.mouseMove(left?w-18:12,left?hgt-22:14);
const list = (n:any):any[] => [n,...(n.children??[]).flatMap(list)];
const inside = (r:any,b:any) => r.x>=b.x-1 && r.y>=b.y-1 && r.x+r.w<=b.x+b.w+1 && r.y+r.h<=b.y+b.h+1;
const outsideRail = (panel:any,rail:any) => panel.x+panel.w+11<=rail.x || panel.x>=rail.x+rail.w+11;
const margin = 6;
const atCorner = (badge:any,pane:any,horizontal:number,vertical:number) => {
  const dx=horizontal ? pane.x+pane.w-badge.x-badge.w : badge.x-pane.x;
  const dy=vertical ? pane.y+pane.h-badge.y-badge.h : badge.y-pane.y;
  return Math.abs(dx-margin)<0.6 && Math.abs(dy-margin)<0.6;
};
const dragTo = async (x:number,y:number,cancel=false) => {
  const from=center(await rect('workspace.mascot.drag'));
  assert((await h.mouseDown(...from)).ok);
  assert((await h.mouseMove((from[0]+x)/2,(from[1]+y)/2)).ok);
  assert((await h.mouseMove(x,y)).ok);
  if(cancel) assert((await h.key('escape')).ok);
  assert((await h.mouseUp(x,y)).ok);
};
try {
  await h.waitForServerReady(30000); await h.resizeWindow(w,hgt);
  assert((await h.clickTestId('workspace.empty.local')).ok);
  await visible('terminal.surface'); await outside();
  step='idle'; await hidden('workspace.mascot.tools');
  const badge = await rect('workspace.mascot.body');
  const canvas = {x:0,y:0,w,h:hgt};
  let pane=await rect('workspace.pane');
  assert(atCorner(badge,pane,left?0:1,left?0:1),'default anchor uses the body-sized pane clearance');
  step='expand'; await hover('workspace.mascot.body'); await visible('workspace.mascot.history'); await pause(320);
  await hidden('workspace.mascot.forward'); // A bare local shell owns no forwarding capability.
  const slots = await Promise.all(['transfer','history'].map(s=>rect('workspace.mascot.'+s)));
  for(let i=0;i<slots.length;i++){
    const [x,y]=center(slots[i]), [bx,by]=center(badge);
    assert(Math.abs(x-bx)<1 && (left?y>by:y<by),left?'top-left rail opens down when it cannot fit above':'bottom-right rail opens upwards by default');
    if(i>0)assert(Math.hypot(x-center(slots[i-1])[0],y-center(slots[i-1])[1])>=28,'slots never overlap');
  }
  await expectAnchor(badge);
  step='transfer hover'; await hover('workspace.mascot.transfer');
  const panel=await rect('transfer.manager');
  const rail=await rect('workspace.mascot.tools');
  assert(inside(panel,pane)&&outsideRail(panel,rail),JSON.stringify({panel,pane,rail}));
  assert.equal(panel.w,360,'empty transfer panel keeps compact width');
  assert.equal(panel.h,162,'empty transfer panel fits beside the mascot');
  assert((await nodes('transfer.header.title')).some((n:any)=>n.text==='传输任务'));
  const [manager]=await nodes('transfer.manager');
  assert(list(manager).some(n=>n.test_id==='transfer.header'),'real manager hierarchy'); assert(!list(manager).some(n=>n.rect.w===32&&n.rect.h===3),'non-draggable panel must not show a handle');
  step='panel hover bridge';
  const panelOnLeft=panel.x<rail.x, sourceEdge=panelOnLeft?slots[0].x:slots[0].x+slots[0].w;
  const panelEdge=panelOnLeft?panel.x+panel.w:panel.x, sourceY=center(slots[0])[1];
  const panelY=Math.min(panel.y+panel.h-8,Math.max(panel.y+8,sourceY));
  assert((await h.mouseMove((sourceEdge+panelEdge)/2,(sourceY+panelY)/2)).ok);
  await pause(75); assert((await h.mouseMove(panelEdge+(panelOnLeft?-12:12),panelY)).ok);
  await pause(380); await visible('transfer.manager');
  if(process.env.ZW_MASCOT_CAPTURE) await h.screenshot(process.env.ZW_MASCOT_CAPTURE);
  step='hover leave'; await outside(); await hidden('transfer.manager'); await hidden('workspace.mascot.tools'); await expectAnchor(badge);
  step='history hover'; await hover('workspace.mascot.body');await visible('workspace.mascot.history');await pause(280);await hover('workspace.mascot.history');const hp=await rect('terminal.command-history');
  assert(inside(hp,pane)&&outsideRail(hp,await rect('workspace.mascot.tools')),'history preview stays beside the complete rail');
  assert.equal(hp.w,330); assert.equal(hp.h,132); await visible('terminal.command-history.empty');
  await outside();await hidden('terminal.command-history');await hidden('workspace.mascot.tools');
  step='click pin'; await hover('workspace.mascot.body'); await visible('workspace.mascot.transfer');await pause(280);await hover('workspace.mascot.transfer');await visible('transfer.manager');
  const [tx,ty]=center(await rect('workspace.mascot.transfer'));assert((await h.clickAt(tx,ty)).ok);await outside();await pause(450);await visible('transfer.manager');
  // Pinning only changes hover lifetime. A press in the terminal still closes
  // the panel and reaches the real terminal input in that same interaction.
  step='pinned transfer outside press';
  const inputRect=await rect('terminal.surface');
  assert((await h.clickAt(inputRect.x+60,inputRect.y+inputRect.h-45)).ok);
  await hidden('transfer.manager');await outside();await hidden('workspace.mascot.tools');await expectAnchor(badge);
  await hover('workspace.mascot.body');await visible('workspace.mascot.transfer');await pause(280);await hover('workspace.mascot.transfer');await visible('transfer.manager');
  assert((await h.clickTestId('workspace.mascot.transfer')).ok);await outside();await pause(450);await visible('transfer.manager');
  assert((await h.clickTestId('transfer.window.close')).ok);await hidden('transfer.manager');await outside();await hidden('workspace.mascot.tools');
  step='badge click open / close at the same anchor';
  const [bx,by] = center(badge);
  await h.clickAt(bx,by); await visible('workspace.mascot.tools');
  await h.clickAt(bx,by); await hidden('workspace.mascot.tools'); await expectAnchor(badge);
  await outside(); await h.clickAt(bx,by); await visible('workspace.mascot.tools'); await outside(); await hidden('workspace.mascot.tools');
  step='drag to all four pane corners';
  // Test controls at the real edges, not synthetic persisted positions. Hover
  // and resize after dragging must not reapply a hidden tool reserve.
  const corners=left?[[1,1],[0,1],[1,0],[0,0]]:[[0,0],[1,0],[0,1],[1,1]];
  for(const [side,edge] of corners){
    await dragTo(side?pane.x+pane.w-1:pane.x+1,edge?pane.y+pane.h-1:pane.y+1);
    const placed=await h.waitFor(async()=>{const r=await rect('workspace.mascot.body');return atCorner(r,pane,side,edge)?r:null;},3500);
    const grab=await rect('workspace.mascot.drag'); assert.deepEqual(grab,placed,'the hit target follows the visible mascot');
    await hover('workspace.mascot.body'); await visible('workspace.mascot.tools'); await pause(280);
    const strip=await rect('workspace.mascot.tools');
    assert(inside(strip,pane),'full tool strip stays within the workspace');
    assert(Math.abs(center(strip)[0]-center(placed)[0])<1 && (edge?strip.y+strip.h<placed.y:strip.y>placed.y+placed.h),'opening follows the vertical direction and leaves the mascot fixed');
    await expectAnchor(placed); await outside(); await hidden('workspace.mascot.tools');
  }
  step='cancel drag restores anchor'; await dragTo(pane.x+pane.w/2,pane.y+pane.h/2,true); await expectAnchor(badge);
  step='saved anchor tracks window resize';
  await h.resizeWindow(left?1440:860,left?900:480);
  await h.waitFor(async()=>atCorner(await rect('workspace.mascot.body'),await rect('workspace.pane'),left?0:1,left?0:1)||null,3500);
  await h.resizeWindow(w,hgt);
  await h.waitFor(async()=>atCorner(await rect('workspace.mascot.body'),await rect('workspace.pane'),left?0:1,left?0:1)||null,3500);
  pane=await rect('workspace.pane');
  step='populated command history uses the real local shell';
  const terminal=await rect('terminal.surface');
  const command="printf '%s\\n' 'ZW_MASCOT_HISTORY_OK'";
  assert((await h.clickAt(terminal.x+60,terminal.y+terminal.h-45)).ok);
  assert((await h.type_(command)).ok); assert((await h.key('enter')).ok);
  await h.waitFor(async()=>(await nodes('terminal.command.metadata.code')).some((n:any)=>n.text==='EXIT 0')||null,5000);
  await outside(); await hover('workspace.mascot.body');await visible('workspace.mascot.history');await pause(280);await hover('workspace.mascot.history');
  const history=await rect('terminal.command-history');
  assert(inside(history,pane)&&outsideRail(history,await rect('workspace.mascot.tools')),'the populated panel preserves lateral placement');
  assert.equal(history.w,386); await visible('terminal.command-history.summary'); await hidden('terminal.command-history.empty');
  const commandRow=await visible('terminal.command-history.record');
  assert(list(commandRow).some((n:any)=>n.text===command),'the row shows the executed command, not a mock result');
  assert((await h.clickAt(...center(commandRow.rect))).ok); await visible('terminal.command-history');
  step='pinned history outside press';
  assert((await h.clickTestId('workspace.mascot.history')).ok);await outside();await pause(450);await visible('terminal.command-history');
  assert((await h.clickAt(terminal.x+60,terminal.y+terminal.h-45)).ok);await hidden('terminal.command-history');
  await outside();await hover('workspace.mascot.body');await visible('workspace.mascot.history');await pause(280);await hover('workspace.mascot.history');await visible('terminal.command-history');
  assert((await h.clickTestId('terminal.command-history.close')).ok); await hidden('terminal.command-history');
  if (process.argv.includes('--group')) {
    // Use the public trusted @grp action, not a direct dispatcher/DB mutation.
    await outside(); step='create local group';
    const [ex,ey]=center(await rect('terminal.surface')); await h.clickAt(ex,ey);
    await pause(1100); await h.type_('@');await visible('terminal.commands'); await h.type_('grp MascotFixture');await h.key('right');await hidden('terminal.commands');await h.key('return'); await visible('groups.workspace');
    await hover('workspace.mascot.body');await visible('workspace.mascot.broadcast');await pause(280);await hover('workspace.mascot.broadcast');
    step='group hover is read-only';const summary=await visible('workspace.mascot.preview');const labels=list(summary).map(n=>n.text??'').join(' ');
    assert(labels.includes('MascotFixture') && labels.includes('个成员 · 已关闭'),labels);await hidden('group.broadcast.card');
    await outside();await hidden('workspace.mascot.preview');await hidden('group.broadcast.card');
    console.log('native group broadcast hover: real group name and state; no approval requested and no broadcast started');
  }
  if (process.argv.includes('--web')) {
    // A local document, no real BMC/remote service or stored account.
    const http=createServer((_,r)=>{r.writeHead(200,{'Content-Type':'text/html'});r.end('<title>Loopback</title><p>Workspace test</p>');});
    await new Promise<void>(done=>http.listen(0,'127.0.0.1',done));
    try {
      const fill=async(id:string,text:string)=>{assert((await h.clickTestId(id)).ok);await h.key('a',{cmd:true});await h.type_(text);};
      const click=async(id:string)=>{await visible(id);assert((await h.clickTestId(id)).ok);};
      step='create loopback Web tab';await click('toolbar.new_session');await click('session.menu.new_web');await visible('web.editor.name');await fill('web.editor.name','Loopback');
      await click('web.editor.mode.preset');await fill('web.editor.url','http://127.0.0.1:'+http.address().port+'/');await click('web.editor.next');await visible('wizard.access.direct');await click('web.editor.next');await visible('web.editor.review');await click('web.editor.open');await visible('web.document');
      step='Web hover read-only';await outside();await hover('workspace.mascot.body');await visible('workspace.mascot.chain');await pause(280);await hover('workspace.mascot.chain');
      const summary=await visible('workspace.mascot.preview');const labels=list(summary).map(n=>n.text??'').join(' ');assert(labels.includes('通信链路')&&labels.includes('Loopback'),labels);
      const gr=summary.rect;assert(inside(gr,canvas),'link summary is fully visible');await h.mouseMove(...center(gr));await pause(400);await visible('workspace.mascot.preview');
      await outside();await hidden('workspace.mascot.preview');await hidden('workspace.mascot.tools');
      step='Web direct forwarding from current owner, without opening details first';
      await hover('workspace.mascot.body');await visible('workspace.mascot.forward');await pause(280);await hover('workspace.mascot.forward');
      const info=await visible('socks.info');assert(inside(info.rect,canvas),'unified forwarding preview within window');
      const body=list(info).filter(shown);
      assert(body.some(n=>n.text==='直接连接') && body.some(n=>n.text==='#Loopback'),'current renderer, not an old SSH rule');
      assert(!body.some(n=>n.test_id==='socks.info.background'),'no empty background section without other forwards');
      assert(!body.some(n=>n.test_id==='socks.info.control'||n.test_id==='socks.info.config'),'direct Web is read-only');
      assert.equal((await nodes('status.background.forward')).length,0,'no separate global toolbar trigger');
      assert((await h.clickTestId('workspace.mascot.forward')).ok);await h.mouseMove(20,20);await pause(450);await visible('socks.info');
      assert((await h.clickAt(100,100)).ok);await hidden('socks.info');
      await outside();await hidden('socks.info');await hidden('workspace.mascot.tools');
      console.log('native embedded Web: live connection status, readable above the native web view, auto-close');
    } finally { await new Promise<void>(done=>{http.close(()=>done());http.closeAllConnections();}); }
  }
  console.log(`native mascot OK: ${left?'light / top-left':'dark / bottom-right'} ${w}×${hgt}; four dragged corners, 6pt body clearance, up/down, cancel and resize, lateral transfer/empty and real populated history, hover bridge, auto-close, click pin and outside dismissal, no fake handle`);
} catch (err) {
  console.error('mascot native failed at '+step,await readFile(join(root,'app.log'),'utf8').then(s=>s.slice(-1300)));
  for(const id of ['workspace.mascot.body','workspace.mascot.tools','workspace.mascot.transfer','transfer.manager','socks.info']) try { console.error(id,(await nodes(id)).map((n:any)=>n.rect)); } catch {}
  throw err;
} finally {
  app.kill('SIGTERM');await exited.catch(()=>{});await log.close();await rm(root,{recursive:true,force:true});
}
