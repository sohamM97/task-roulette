// Drives a web build of the app in headless Chrome over the DevTools protocol.
// claude-runs.md shows how to use it.
import {spawn} from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const MIME = {
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.json': 'application/json',
  '.png': 'image/png',
  '.wasm': 'application/wasm',
  '.webp': 'image/webp',
};

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// Runs in the page. Lists the labelled nodes of Flutter's semantics tree.
const LIST_NODES = `(() => {
  const nodes = [];
  const walk = (root) => {
    for (const e of root.querySelectorAll('*')) {
      if (e.shadowRoot) walk(e.shadowRoot);
      const isInput = /^(INPUT|TEXTAREA)$/.test(e.tagName);
      if (!isInput && !e.tagName.toLowerCase().startsWith('flt-semantics')) continue;
      const ownText = [...e.childNodes]
          .filter((n) => n.nodeType === 3 || n.tagName === 'SPAN')
          .map((n) => n.textContent).join('').trim();
      const label = e.getAttribute('aria-label') || ownText || (isInput ? '<input>' : '');
      if (!label) continue;
      const box = e.getBoundingClientRect();
      nodes.push({
        label,
        disabled: e.getAttribute('aria-disabled') === 'true',
        x: box.x + box.width / 2, y: box.y + box.height / 2,
        width: box.width, height: box.height,
      });
    }
  };
  walk(document);
  return nodes;
})()`;

/** Serves the build in `root` and starts Chrome. Screenshots go to `out`. */
export async function start({root, out}) {
  fs.mkdirSync(out, {recursive: true});
  const server = http.createServer((request, response) => {
    // With the leading "/", normalize drops any ".." that would leave `root`.
    const name = path.normalize('/' + decodeURIComponent(request.url.split('?')[0]));
    const file = path.join(root, name.endsWith('/') ? name + 'index.html' : name);
    fs.readFile(file, (error, data) => {
      response.writeHead(error ? 404 : 200, {
        'content-type': MIME[path.extname(file)] ?? 'application/octet-stream',
      });
      response.end(data);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}/`;

  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'manual-test-chrome-'));
  const chrome = spawn('google-chrome', [
    '--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`,
    '--no-first-run', '--enable-unsafe-swiftshader', 'about:blank',
  ], {stdio: ['ignore', 'ignore', 'pipe']});
  const chromeExit = new Promise((resolve) => chrome.once('exit', resolve));
  const address = await new Promise((resolve, reject) => {
    let log = '';
    chrome.once('error', reject);
    chrome.stderr.on('data', (data) => {
      log += data;
      const match = log.match(/ws:\/\/\S+/);
      if (match) resolve(match[0]);
    });
    setTimeout(() => reject(new Error(`Chrome did not start: ${log}`)), 15000).unref();
  });

  const socket = new WebSocket(address);
  await new Promise((resolve) => { socket.onopen = resolve; });
  const pending = new Map();
  const listeners = [];
  let lastId = 0;
  socket.onmessage = ({data}) => {
    const message = JSON.parse(data);
    if (!message.id) return listeners.forEach((listener) => listener(message));
    const {resolve, reject} = pending.get(message.id);
    pending.delete(message.id);
    if (message.error) reject(new Error(JSON.stringify(message.error)));
    else resolve(message.result);
  };
  const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    pending.set(++lastId, {resolve, reject});
    socket.send(JSON.stringify({id: lastId, method, params, sessionId}));
  });

  /** Opens a page with its own empty storage. `query` goes after the "?". */
  async function page(name, width, height, query = '') {
    const {browserContextId} = await send('Target.createBrowserContext');
    const {targetId} = await send('Target.createTarget', {url: 'about:blank', browserContextId});
    const {sessionId} = await send('Target.attachToTarget', {targetId, flatten: true});
    const call = (method, params) => send(method, params, sessionId);
    const errors = [];
    listeners.push(({sessionId: source, method, params}) => {
      if (source !== sessionId) return;
      if (method === 'Runtime.exceptionThrown') {
        errors.push(params.exceptionDetails.exception?.description ?? params.exceptionDetails.text);
      } else if (method === 'Runtime.consoleAPICalled' && params.type === 'error') {
        errors.push(params.args.map((a) => a.value ?? a.description).join(' '));
      }
    });
    await call('Runtime.enable');
    await call('Page.enable');
    await call('Emulation.setDeviceMetricsOverride',
        {width, height, deviceScaleFactor: 1, mobile: false});
    await call('Emulation.setTouchEmulationEnabled', {enabled: true});

    const evaluate = async (expression) =>
      (await call('Runtime.evaluate', {expression, returnByValue: true})).result.value;
    const touch = (type, points, timestamp) =>
      call('Input.dispatchTouchEvent', {type, touchPoints: points, timestamp});

    const nodes = () => evaluate(LIST_NODES);
    const text = async () =>
      (await nodes()).map((n) => n.label.replace(/\n/g, ' | ')).join(' || ');
    /** The smallest node on screen whose label matches, or undefined. */
    const find = async (pattern) => (await nodes())
        .filter((n) => pattern.test(n.label))
        .sort((a, b) => a.width * a.height - b.width * b.height)[0];
    const waitFor = async (pattern, timeout = 8000) => {
      const deadline = Date.now() + timeout;
      while (Date.now() < deadline) {
        const node = await find(pattern);
        if (node) return node;
        await sleep(100);
      }
      throw new Error(`${name}: ${pattern} is not on screen. On screen: ${await text()}`);
    };
    const tapAt = async (x, y) => {
      await touch('touchStart', [{x, y}]);
      await sleep(40);
      await touch('touchEnd', []);
      await sleep(600);
    };

    return {
      errors, call, nodes, text, find, waitFor, tapAt,
      tap: async (pattern) => {
        const {x, y} = await waitFor(pattern);
        await tapAt(x, y);
      },
      /** Types into the focused field. */
      type: async (value) => {
        await call('Input.insertText', {text: value});
        await sleep(400);
      },
      /** A slow drag that stops before the finger lifts. */
      drag: async (x, y, dx, dy = 0) => {
        await touch('touchStart', [{x, y}]);
        for (let i = 1; i <= 10; i++) {
          await touch('touchMove', [{x: x + dx * i / 10, y: y + dy * i / 10}]);
        }
        await sleep(200);
        await touch('touchEnd', []);
        await sleep(800);
      },
      /** A quick swipe. Its timestamps are set here, so that a slow renderer
       * does not make the finger look as if it stopped before lifting. */
      flick: async (x, y, dx, dy = 0) => {
        const begin = Date.now() / 1000;
        const sent = [touch('touchStart', [{x, y}], begin)];
        for (let i = 1; i <= 8; i++) {
          await sleep(8);
          sent.push(touch('touchMove',
              [{x: x + dx * i / 8, y: y + dy * i / 8}], begin + i * 0.01));
        }
        sent.push(touch('touchEnd', [], begin + 0.085));
        await Promise.all(sent);
        await sleep(900);
      },
      shot: async (label) => {
        const file = path.join(out, `${name}-${label}.png`);
        const {data} = await call('Page.captureScreenshot', {format: 'png'});
        fs.writeFileSync(file, Buffer.from(data, 'base64'));
        return file;
      },
      /** Opens the app and turns on the semantics tree that `nodes` reads. */
      load: async () => {
        await call('Page.navigate', {url: base + (query && `?${query}`)});
        const placeholder = `document.querySelector('flt-semantics-placeholder')`;
        for (let i = 0; i < 150 && !await evaluate(`!!${placeholder}`); i++) await sleep(100);
        await evaluate(`${placeholder}?.click()`);
        await waitFor(/Stats/, 15000);
        await sleep(800);
      },
    };
  }

  /** Closes Chrome and the server, and deletes the browser profile. */
  async function stop() {
    chrome.kill();
    await chromeExit;
    socket.close();
    server.close();
    server.closeAllConnections();
    fs.rmSync(profile, {recursive: true, force: true, maxRetries: 5, retryDelay: 200});
  }

  return {page, stop};
}
