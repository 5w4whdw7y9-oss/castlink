// 极简 Chrome DevTools Protocol 驱动：只用 Node 自带的 fetch / WebSocket（Node ≥ 22），不依赖 puppeteer。
// 起的是独立的无头实例 + 临时 profile，不会碰到正在使用的浏览器。
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** 没给 CHROME_BIN 时去哪儿找 Chrome：Mac 上是装在「应用程序」里的那一个，别处靠 PATH 里的 google-chrome。 */
const defaultChrome = process.platform === 'darwin'
  ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'google-chrome';

/**
 * 起一个无头 Chrome。调试口默认让系统挑一个空着的（`port` 给 0），想固定就给一个数。
 *
 * 口是哪一个、浏览器那条调试连接在哪儿，都从刚起的这个进程自己打出来的那一行里读（`DevTools listening on
 * ws://…`），不是照着口号去连：同一台机器上另一个 Chrome 已经占着那个口的时候，刚起的这一个绑不上、却照样
 * 活着，照着口号连上去的是别人的那个浏览器——两趟各跑各的检查就串在一起了，那一个被它的主人关掉时，这一趟
 * 的每个请求都再也等不到回音（撞上过：固定用 9333 的两趟同时跑）。读不到那一行就是没起来或者口被占着，
 * 当场报错。
 */
export async function launchChrome({ port = 0, binary = process.env.CHROME_BIN || defaultChrome } = {}) {
  const profile = mkdtempSync(join(tmpdir(), 'castlink-e2e-chrome-'));
  const child = spawn(binary, [
    '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--disable-background-networking',
    '--disable-extensions', '--mute-audio', '--window-size=1280,800', 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'pipe'] });
  let stderr = '', exited = false;
  child.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(-20000); });
  child.once('exit', () => { exited = true; });
  let listening = null;
  for (let attempt = 0; attempt < 150 && !listening && !exited; attempt++) {
    listening = /DevTools listening on (ws:\/\/[^\s/]+:(\d+)\/\S+)/.exec(stderr);
    if (!listening) await sleep(100);
  }
  const giveUp = (why) => {
    try { child.kill('SIGKILL'); } catch {}
    try { rmSync(profile, { recursive: true, force: true }); } catch {}
    return new Error(`${why}（${binary}）：\n${stderr}`);
  };
  if (!listening) throw giveUp(port ? `Chrome 没起来，或者调试口 ${port} 被别的进程占着` : 'Chrome 没起来');
  const base = `http://127.0.0.1:${listening[2]}`;
  let version = null;
  for (let attempt = 0; attempt < 50 && !version; attempt++) {
    try { version = await (await fetch(`${base}/json/version`)).json(); } catch { await sleep(100); }
  }
  if (!version) throw giveUp('Chrome 的调试口没有应答');
  const browser = await Connection.open(listening[1]);
  return {
    version,
    /** 调试口实际是哪一个（`port` 给 0 时是系统挑的）。 */
    port: Number(listening[2]),
    /** 每个页面开在独立窗口里：互不遮挡，都算「可见」（后台标签页的动画帧与视频会被浏览器暂停）。 */
    async newPage() {
      const { targetId } = await browser.send('Target.createTarget', { url: 'about:blank', newWindow: true });
      return Page.attach(`ws://127.0.0.1:${listening[2]}/devtools/page/${targetId}`, base, targetId);
    },
    async close() {
      browser.close();
      child.kill('SIGTERM');
      await sleep(300);
      try { child.kill('SIGKILL'); } catch {}
      try { rmSync(profile, { recursive: true, force: true }); } catch {}
    },
  };
}

/**
 * 一条 CDP WebSocket：请求按 id 配对响应，其余消息交给 onEvent。
 * 连接没了（浏览器退了、页面关了）：还在等回音的请求当场报错，之后再发的也当场报错——不然调用的人一直等下去。
 */
class Connection {
  static open(wsUrl, onEvent = () => {}) {
    return new Promise((resolve, reject) => {
      const connection = new Connection();
      Object.assign(connection, { nextId: 1, pending: new Map(), gone: false });
      connection.ws = new WebSocket(wsUrl);
      connection.ws.onerror = () => reject(new Error(`CDP 连接失败：${wsUrl}`));
      connection.ws.onopen = () => resolve(connection);
      connection.ws.onclose = () => {
        connection.gone = true;
        const waiting = [...connection.pending.values()];
        connection.pending.clear();
        for (const waiter of waiting) waiter.reject(new Error(`CDP 连接断了，${waiter.method} 没等到回音：${wsUrl}`));
      };
      connection.ws.onmessage = (event) => {
        const message = JSON.parse(event.data);
        if (message.id && connection.pending.has(message.id)) {
          const waiter = connection.pending.get(message.id);
          connection.pending.delete(message.id);
          if (message.error) waiter.reject(new Error(message.error.message)); else waiter.resolve(message.result);
        } else {
          onEvent(message);
        }
      };
    });
  }

  send(method, params = {}) {
    if (this.gone) return Promise.reject(new Error(`CDP 连接已经断了，${method} 发不出去`));
    const id = this.nextId++;
    const answer = new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
    // 发了不等回音的那几处（连接断的时候它们也会报错）不该因为没人接这个错把整个进程带走；等着的人照样收到。
    answer.catch(() => {});
    return answer;
  }

  close() { try { this.ws.close(); } catch {} }
}

export class Page {
  static async attach(wsUrl, base, targetId) {
    const page = new Page();
    Object.assign(page, { base, targetId, console: [], exceptions: [], listeners: new Map() });
    page.connection = await Connection.open(wsUrl, (message) => {
      const listener = page.listeners.get(message.method);
      if (listener) listener(message.params);
      if (message.method === 'Runtime.consoleAPICalled') {
        page.console.push(`[${message.params.type}] ` + message.params.args.map((a) => a.value ?? a.description ?? '').join(' '));
      } else if (message.method === 'Runtime.exceptionThrown') {
        const details = message.params.exceptionDetails;
        page.exceptions.push((details.exception && details.exception.description) || details.text);
      } else if (message.method === 'Log.entryAdded') {
        page.console.push(`[${message.params.entry.level}] ${message.params.entry.text}`);
      }
    });
    await page.send('Runtime.enable');
    await page.send('Page.enable');
    await page.send('Log.enable');
    // 固定视口，触控坐标的期望值才能精确计算。
    await page.send('Emulation.setDeviceMetricsOverride', { width: 1280, height: 800, deviceScaleFactor: 1, mobile: false });
    return page;
  }

  send(method, params = {}) { return this.connection.send(method, params); }

  /** 订阅一种 CDP 事件（一种事件只留一个处理函数；先 send 对应的 `<域>.enable`）。 */
  on(method, handler) { this.listeners.set(method, handler); }

  async goto(url) { await this.send('Page.navigate', { url }); }

  /** 在页面里求值（表达式可返回 Promise），结果按值取回。 */
  async eval(expression) {
    const result = await this.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (result.exceptionDetails) {
      const details = result.exceptionDetails;
      throw new Error('页面内求值抛错：' + ((details.exception && details.exception.description) || details.text));
    }
    return result.result.value;
  }

  /** 轮询直到表达式为真；超时抛错并带上最后一次的值。 */
  async waitFor(expression, { timeout = 15000, interval = 50, what = expression } = {}) {
    const deadline = Date.now() + timeout;
    let last;
    while (Date.now() < deadline) {
      try { last = await this.eval(expression); if (last) return last; } catch (error) { last = String(error); }
      await sleep(interval);
    }
    throw new Error(`等待超时（${timeout}ms）：${what}；最后值 = ${JSON.stringify(last)}`);
  }

  async screenshot(path) {
    const result = await this.send('Page.captureScreenshot', { format: 'png' });
    writeFileSync(path, Buffer.from(result.data, 'base64'));
    return path;
  }

  /** `button`：按的是哪个键（默认左键；右键是 'right'，这时 `buttons` 给 2）。 */
  mouse(type, x, y, buttons = 0, button = 'left') {
    return this.send('Input.dispatchMouseEvent', {
      type, x, y, button: type === 'mouseMoved' ? (buttons ? button : 'none') : button, buttons, clickCount: type === 'mouseMoved' ? 0 : 1,
    });
  }

  touch(type, points) {
    return this.send('Input.dispatchTouchEvent', { type, touchPoints: points.map((p) => ({ x: p.x, y: p.y, id: p.id })) });
  }

  /** 滚轮（触控板两指滑动也是它）。`ctrl`：按着 Ctrl——触控板两指捏合，浏览器报成的就是带 Ctrl 的滚轮。 */
  wheel(x, y, deltaX, deltaY, ctrl = false) {
    return this.send('Input.dispatchMouseEvent', { type: 'mouseWheel', x, y, deltaX, deltaY, modifiers: ctrl ? 2 : 0 });
  }

  /** 把页面所在窗口最小化（'minimized'，页面变为 hidden）或恢复（'normal'）。 */
  async windowState(state) {
    const { windowId } = await this.send('Browser.getWindowForTarget');
    await this.send('Browser.setWindowBounds', { windowId, bounds: { windowState: state } });
  }

  async close() {
    try { await fetch(`${this.base}/json/close/${this.targetId}`); } catch {}
    this.connection.close();
  }
}
