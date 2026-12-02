/** Production transfer rows in an isolated native window; no network or user data. */
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdtemp,mkdir,open,readFile,writeFile,rm} from 'node:fs/promises';
import {dirname,join,resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
const binary=resolve(process.argv[2]),out=resolve(process.argv[3]);
const h=await import(pathToFileURL(resolve(dirname(binary),'../share/zenit/harness/client.ts')).href);
await mkdir(out,{recursive:true});
const iso=await mkdtemp('/tmp/zw-transfer-progress-'),rpc=join(iso,'rpc');await mkdir(rpc);
process.env.ZENIT_E2E_FILE_RPC_DIR=rpc;
const log=await open(join(out,'app.log'),'w');
const app=spawn(binary,[],{env:{...process.env,ZENIT_E2E_FILE_RPC_DIR:rpc,ZEROWORK_DATA_DIR:join(iso,'data'),ZENIT_E2E_BACKGROUND:'1',ZENIT_E2E_ISOLATE_POINTER:'1'},stdio:['ignore',log.fd,log.fd]});
const ended=new Promise(r=>app.once('close',r));
const shown=(n:any)=>n?.rect?.w>0&&n.rect.h>0&&n.hidden!==true&&n.visible!==false&&(n.effective_opacity??1)>0;
const visible=(id:string)=>h.waitFor(async()=>(await h.query(id)).find(shown)??null,10000);
const report:any={passed:false,pid:app.pid,binary,checks:[],captures:[]};
async function click(id:string){const n=await visible(id);assert((await h.clickAt(n.rect.x+n.rect.w/2,n.rect.y+n.rect.h/2)).ok)}
try{
 await h.waitForServerReady();assert.equal(Number(JSON.parse(await readFile(join(rpc,'owner.json'),'utf8')).pid),app.pid);
 for(const [width,height] of [[1440,900],[860,480]]){
  await h.resizeWindow(width,height);await visible('transfer.manager');await h.sleep(150);
  const rows=(await h.query('transfer.task')).filter(shown);
  const eta=(await h.query('transfer.task.eta')).filter(shown);assert(eta.length>=2);
  for(const item of eta){assert(item.text.startsWith('剩余 '),item.text);const row=rows.find((r:any)=>item.rect.y>=r.rect.y&&item.rect.y+item.rect.h<=r.rect.y+r.rect.h);assert(row);assert(item.rect.x>=row.rect.x&&item.rect.x+item.rect.w<=row.rect.x+row.rect.w+.5)}
  for(const id of ['transfer.task.bytes','transfer.task.speed','transfer.task.percent','transfer.task.status'])assert((await h.query(id)).some(shown),id+' remains visible');
  const name=`progress-${width}`;assert((await h.screenshot(join(out,name+'.png'))).ok);
  const tree=await h.query('transfer.manager');await writeFile(join(out,name+'.json'),JSON.stringify(tree,null,2));report.captures.push(name);
 }
 report.checks.push('Real production 76px cards show bytes, percentage, sampled speed, remaining time and phase at 1440x900 and 860x480');
 await h.clickAt(5,420);await h.waitFor(async()=>!(await h.query('transfer.manager')).some(shown)||null,5000);
 assert.equal(app.exitCode,null);await click('transfer.preview.reopen');await visible('transfer.manager');
 report.checks.push('Outside click hides the populated transfer list; the same window can reopen it');
 report.passed=true;
}catch(error){report.error=String(error);process.exitCode=1;await h.screenshot(join(out,'failure.png')).catch(()=>{})}
finally{if(app.exitCode===null&&app.signalCode===null)app.kill('SIGTERM');await ended;await log.close();await rm(iso,{recursive:true,force:true});await writeFile(join(out,'report.json'),JSON.stringify(report,null,2));console.log(JSON.stringify(report))}
