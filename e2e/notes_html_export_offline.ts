// Synthetic, no user Note data, no normal browser profile and no internet.
// Requires an existing macOS Chromium browser, Zig and sandbox-exec. Run:
//   node e2e/notes_html_export_offline.ts
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtemp, readFile, readdir, realpath, rm } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const root = await realpath(await mkdtemp(join(tmpdir(), 'zw-notes-export-offline-')));
const file = join(root, 'synthetic.html');
const chrome = process.env.ZW_OFFLINE_CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
let browser: ReturnType<typeof spawn> | null = null;
let browserStderr = '';
try {
  execFileSync('zig', ['run', '--dep', 'note_html_export', '-Mroot=e2e/notes_html_export_fixture.zig',
    '-Mnote_html_export=src/plugins/notes/html_export.zig', '--', file], { cwd: repo, timeout: 60000, stdio: 'pipe' });
  assert.deepEqual(await readdir(root), ['synthetic.html']);
  const source = await readFile(file, 'utf8');
  assert(!source.includes(root) && !source.includes(homedir()));
  assert(source.indexOf('Content-Security-Policy') >= 0);
  assert(source.indexOf('Content-Security-Policy') < source.indexOf('<style>'));
  // Catch an accidental resource attribute even if CSP blocks its request.
  // srcset may contain multiple resource candidates; href remains a click-only link.
  const hasExternalResourceAttribute = (markup: string) => {
    const resourceAttributes = /(?:^|\s)(src|srcset|poster|action)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/gi;
    for (const match of markup.matchAll(resourceAttributes)) {
      const value = match[2] ?? match[3] ?? match[4];
      if (/^\s*(?:https?:)?\/\//i.test(value)) return true;
      if (match[1].toLowerCase() === 'srcset' && /,\s*(?:https?:)?\/\//i.test(value)) return true;
    }
    return false;
  };
  for (const forbidden of [
    '<img src="https://example.invalid/leak.png">',
    "<video\tPOSTER = 'http://example.invalid/leak.png'>",
    '<img src=https://example.invalid/leak.png>',
    '<img srcset="data:image/png;base64,abc 1x, //example.invalid/leak.png 2x">',
    '<form action = \n "https://example.invalid/leak">',
  ]) assert(hasExternalResourceAttribute(forbidden), 'negative resource fixture not rejected: ' + forbidden);
  assert(!hasExternalResourceAttribute('<a href="https://example.invalid/">allowed click-only link</a>'));
  assert(!hasExternalResourceAttribute('<img src="data:image/jpeg;base64,//8A">'));
  assert(!hasExternalResourceAttribute(source), 'export source unexpectedly names a network resource');
  const home = await realpath(homedir());
  assert(!root.startsWith(home + '/'), 'temporary fixture must be outside the original profile home');
  browser = spawn('/usr/bin/sandbox-exec', [
    // Chrome binds a Unix-domain profile singleton even when headless.
    // Permit its local listener, not outbound sockets or IP listeners.
    '-p', '(version 1) (allow default) (deny network*) ' +
      '(allow network-bind (local unix-socket)) (allow network-inbound (local unix-socket)) ' +
      `(deny file-read* file-write* (subpath ${JSON.stringify(home)}))`,
    chrome, '--headless', '--no-sandbox', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--disable-component-update', '--disable-extensions',
    '--use-mock-keychain', '--password-store=basic', '--remote-debugging-pipe',
    '--user-data-dir=' + join(root, 'isolated-profile'), 'about:blank',
  ], {
    cwd: root,
    env: { PATH: '/usr/bin:/bin', HOME: root, CFFIXED_USER_HOME: root, TMPDIR: root, LANG: 'en_US.UTF-8' },
    stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'],
  });
  const controlIn = browser.stdio[3]!;
  const controlOut = browser.stdio[4]!;
  assert('write' in controlIn && 'on' in controlOut);
  const pending = new Map<number, (message: any) => void>();
  let next = 1;
  let carry = '';
  browser.stderr?.on('data', (chunk) => { browserStderr = (browserStderr + String(chunk)).slice(-4000); });
  controlOut.setEncoding('utf8');
  controlOut.on('data', (chunk) => {
    carry += String(chunk);
    let split: number;
    while ((split = carry.indexOf('\0')) >= 0) {
      const json = carry.slice(0, split);
      carry = carry.slice(split + 1);
      if (!json) continue;
      const message = JSON.parse(json);
      const deliver = pending.get(message.id);
      if (deliver) {
        pending.delete(message.id);
        deliver(message);
      }
    }
  });

  const command = (method: string, params = {}, sessionId?: string) => new Promise<any>((resolveCommand, reject) => {
    const id = next++;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error('offline CDP timed out: ' + method + '\n' + browserStderr));
    }, 6000);
    pending.set(id, (message) => {
      clearTimeout(timer);
      if (message.error) reject(new Error(JSON.stringify(message.error)));
      else resolveCommand(message.result);
    });
    controlIn.write(JSON.stringify({ id, method, params, sessionId }) + '\0');
  });
  const { targetId } = await command('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await command('Target.attachToTarget', { targetId, flatten: true });
  const url = pathToFileURL(file).href;
  await command('Page.navigate', { url }, sessionId);
  let state: any = null;
  for (let check = 0; check < 40; check++) {
    const result = await command('Runtime.evaluate', {
      expression: `(async () => {
        if (location.href !== ${JSON.stringify(url)} || document.readyState !== "complete") return null;
        const image = document.querySelector("img");
        await image.decode();
        const formulas = [...document.querySelectorAll("math")];
        const raised = formulas[0]?.querySelector('msup');
        const fraction = formulas[1]?.querySelector('mfrac');
        const figures = [...document.querySelectorAll('.flow-figure svg')];
        const svg = figures[0];
        const flowNodes = svg ? [...svg.querySelectorAll('.flow-node')] : [];
        const flowLabels = svg ? [...svg.querySelectorAll('.flow-label:not(.flow-label-edge)')] : [];
        const placedInside = (node, text) => {
          const r = node.getBBox(), t = text.getBBox();
          return r.width > 0 && t.width > 0 && t.x >= r.x && t.y >= r.y &&
            t.x + t.width <= r.x + r.width && t.y + t.height <= r.y + r.height;
        };
        const verticalCenters = parent => Array.from(parent?.children || [], child => {
          const r = child.getBoundingClientRect();
          return r.height > 0 && r.width > 0 ? r.top + r.height/2 : null;
        });
        return {
          dimensions: [image.naturalWidth, image.naturalHeight],
          mathNamespace: formulas.every(n => n.namespaceURI === 'http://www.w3.org/1998/Math/MathML'),
          mathDisplay: formulas.map(n => n.getAttribute('display')),
          mathSource: formulas[0]?.querySelector('annotation')?.textContent,
          scriptCenters: verticalCenters(raised), fractionCenters: verticalCenters(fraction),
          inertText: formulas[2]?.querySelector('mtext')?.textContent,
          imageCount: document.querySelectorAll('img').length,
          flow: svg && { count: figures.length, namespace: svg.namespaceURI,
            labels: flowLabels.map(n => n.textContent), edgeLabel: svg.querySelector('.flow-label-edge')?.textContent,
            edges: svg.querySelectorAll('polyline.flow-edge').length, leftToRight: flowNodes[0].getBBox().x < flowNodes[1].getBBox().x,
            contained: flowLabels.every((n,i) => placedInside(flowNodes[i],n)),
            unsafe: svg.querySelectorAll('[href],a,image,foreignObject,script,[onload]').length,
            arrow: svg.querySelectorAll('polygon.flow-head').length },
          resourceAttributes: Array.from(document.querySelectorAll("[src],[srcset],[poster],[action]"), node =>
            Array.from(node.attributes).filter(a => ["src", "srcset", "poster", "action"].includes(a.name.toLowerCase()))
              .map(a => [node.localName, a.name.toLowerCase(), a.value])).flat(),
          text: document.body.textContent,
          styles: document.styleSheets[0].cssRules.length,
          unsafeNodes: document.querySelectorAll("script,iframe,form,object,embed").length,
        };
      })()`,
      returnByValue: true, awaitPromise: true,
    }, sessionId);
    assert(!result.exceptionDetails, JSON.stringify(result.exceptionDetails));
    state = result.result.value;
    if (state) break;
    await new Promise(resolveWait => setTimeout(resolveWait, 80));
  }
  assert(state, 'offline renderer reached the synthetic file');
  assert.deepEqual(state.dimensions, [1, 1]);
  assert.equal(state.resourceAttributes.length, 1);
  const [[tag, attribute, value]] = state.resourceAttributes;
  assert.equal(tag, 'img');
  assert.equal(attribute, 'src');
  assert(value.startsWith('data:image/png;base64,'));
  assert(state.text.includes('中文正文') && state.text.includes('$\\unknown$') && state.text.includes('<script>不要执行</script>'));
  assert(state.mathNamespace);
  assert.deepEqual(state.mathDisplay, ['inline', 'block', 'inline']);
  assert.equal(state.mathSource, 'x^2');
  assert.equal(state.inertText, '</mtext><img>');
  assert.equal(state.imageCount, 1);
  assert.deepEqual(state.flow, { count: 1, namespace: 'http://www.w3.org/2000/svg', labels: ['起点', '目的'],
    edgeLabel: '文本', edges: 1, leftToRight: true, contained: true, unsafe: 0, arrow: 1 });
  assert(state.text.includes('sequenceDiagram') && state.text.includes('A->>B: 不支持'));
  for (const centers of [state.scriptCenters, state.fractionCenters]) {
    assert.equal(centers.length, 2); assert(centers.every(Number.isFinite));
  }
  assert(state.scriptCenters[0] > state.scriptCenters[1], 'superscript is raised in the offline browser');
  assert(state.fractionCenters[0] < state.fractionCenters[1], 'fraction numerator is above its denominator');
  assert(state.text.includes('https://example.invalid/never-load.png'));
  assert.equal(state.unsafeNodes, 0);
  assert(state.styles > 0, 'the hash-bound static CSS is accepted under CSP');
  await command('Target.closeTarget', { targetId });
  console.log('PASS offline Note HTML: native MathML geometry, inert SVG flowchart with contained CJK labels, unsupported source fallbacks, embedded PNG, CSP and network deny.');
} finally {
  const process = browser;
  if (process && process.exitCode === null && process.signalCode === null) {
    const stopped = new Promise<void>((resolveStop) => process.once('exit', () => resolveStop()));
    process.kill('SIGTERM');
    const watchdog = setTimeout(() => process.kill('SIGKILL'), 2500);
    try { await stopped; } finally { clearTimeout(watchdog); }
  }
  await rm(root, { recursive: true, force: true });
}
