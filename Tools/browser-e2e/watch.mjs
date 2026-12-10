// 远程观众：拿无头的真 Chrome 去看一台正在投屏的手机（或者任何一个浏览器接收端）的接收页，
// 不用人盯着屏幕就知道「页面连上没有、收到几帧、解出来几帧、画面多大」，并截图留证。
//
// 用法：
//   node Tools/browser-e2e/watch.mjs http://<手机地址>:8080/ [--seconds 20] [--out <目录>] [--port <调试口>]
//                                    [--tap <横>,<纵>@<第几秒>]… [--record <文件>] [--sound] [--silent-at <第几秒>]
//                                    [--window <宽>x<高>] [--drag <横>,<纵>-<横>,<纵>@<从第几秒>-<到第几秒>[/<隔几秒>]]
//                                    [--follows] [--resize <宽>x<高>@<第几秒>]… [--reload <第几秒>]…
//
// 输出：每秒一行（连接状态、解码方式、收到 / 画得下 / 上屏的帧数、画面尺寸），最后一行是结论；<目录> 里有
// first.png（头一回有画面时）、last.png（结束时）、stats.json（每秒的原始读数）。
// 退出码：出过画面 0；连上了但一帧都没上屏 1；页面都没打开 2。
//
// 不带 --tap 时它只是一个观众：和别的浏览器打开这一页做的事一样，不往手机上写任何东西。
// 带 --tap 时在第几秒往画面上点一下（横、纵是画面里的比例，0,0 左上、1,1 右下；可以写多个），
// 点之前和点之后 1.5 秒各截一张（tap<序号>-before.png / tap<序号>-after.png）——验「触摸回得去」用，
// 点的是真手机的车载界面，点哪儿自己想清楚。
// 带 --drag 时在那一段时间里隔一会儿（默认 0.5 秒）在画面上拖一下，从头一个点拖到第二个点，下一回反着拖回来
// （横、纵同样是画面里的比例）——要画面一直在动时用（量弱网：静着的画面码率太低，限速限不到它）。拖的是真
// 手机的车载界面：地图会跟着挪、列表会跟着滚，往哪儿拖自己想清楚。结尾报一共拖了几回。
// 这位观众只是来看的：地址上自动带 follow=0，画面多大不由它定（接收端「跟着看的那块屏出流」时只听不带这个
// 参数的观众）。要它当「该听的那位」（验跟屏出流）时给 --follows；--resize 在第几秒把窗口改成另一个大小（可以
// 写多个）——接收端应当在窗口稳定 2.5 秒、离上一次换尺寸够 10 秒之后按新窗口重新出画面，每秒那一行里的
// 「画面 宽x高」和「第几条连接」看得出换没换、什么时候换的。带 --follows 时另外每 50 毫秒看一眼，把连接、
// 画面尺寸、卡片上的字每一次变化连同时刻列在结尾（「变化：」）——量「窗口变了 → 说正在调整 → 连回来 → 新尺寸
// 的画面」各隔多久用。
// 带 --sound 时替用户点一下页面上那颗「开启声音」的按钮（浏览器不让没人点过的页面出声），之后每秒报声音排播了
// 几包——验「声音到了浏览器、真的在放」用。点的是页面自己的按钮，不是画面，手机那头收不到触摸。
// 带 --record 时把页面从接收端收到的每一条二进制消息原样存下来（一条一段：4 字节长度、8 字节到达时刻
// 的毫秒数（双精度）、消息本身，都是大端）——拿真手机的码流回来分析、回放用；怎么读见 stream-facts.mjs。
// 带 --silent-at 时这位观众不直接连接收端，而是经过本机的一段「线」；到了那一秒，线上已有的连接悄悄哑掉
// （两头都不关，字节不再过），之后新来的连接照常通——摆的是「对面没了、浏览器这头的连接却还连着」（手机掉了
// 一次网又回来那种）。之后报页面过了多久发现并撇开那条连接、多久连上新的、多久重新收到画面。只动这位观众
// 自己的连接；接收端那头看到的是一位观众收不动了（它那条连接一直留到这个工具退出才关）、又来了一位。
// 带 --reload 时在第几秒把页面刷新一次（可以写多个），然后盯着新载入的那一页多久重新出画面（最多 8 秒，这一段里
// 每秒一行的读数停着），结尾列出每一次各用了多久——验「同一个页面连着刷新」用：内容源是车载界面时，每要一个
// 关键帧手机就把编码器拆了重建，所以接收端对同一个页面 5 秒里最多为「刚连上」要一次；紧挨着上一个关键帧（2 秒
// 以内）刷新的从接收端留着的那一段接上、很快出画面，别的要等到离上一次要够 5 秒（本机量的是不到 3 秒）。刷新
// 之后页面里的数从零数起（页面的编号存在本地存储里，刷新不变）。
// 结束时页面要是没连着，结尾多报一行「收场」：对面说没说过收场、卡片上写着什么——手机自己停的时候应当是说过的。
// 调试口（--port）不给就让系统挑一个空着的：同一台机器上几位观众、几趟检查可以同时跑，各用各的浏览器。
// 带 --window 时这位观众的窗口就是这么大（屏幕像素，设备像素比 1）。给成和码流一样大（比如 1920x1080），
// 截图就是一个画面像素对一个屏幕像素，没有被浏览器缩放过——要从截图上看清不清楚、量界面有多大时用。
// 不给是 1280x800（比 1080p 的画面小，截图是缩小过的）。
// 手机和这台机器要在同一个网段（接收端只收同网段来的观众）。
import { closeSync, mkdirSync, openSync, writeFileSync, writeSync } from 'node:fs';
import { connect as connectTCP, createServer as createTCPServer } from 'node:net';
import { join } from 'node:path';
import { launchChrome, sleep } from './cdp.mjs';

const args = process.argv.slice(2);
const url = args.find((a) => /^https?:\/\//.test(a));
const option = (name, fallback) => {
  const at = args.indexOf(`--${name}`);
  return at >= 0 && at + 1 < args.length ? args[at + 1] : fallback;
};
if (!url) {
  console.error('用法：node Tools/browser-e2e/watch.mjs http://<地址>:<端口>/ [--seconds 20] [--out <目录>] [--port <调试口>]');
  process.exit(2);
}
const seconds = Number(option('seconds', '20'));
const out = option('out', `/tmp/castlink-watch-${Date.now()}`);
const port = Number(option('port', '0'));
const taps = args.flatMap((arg, at) => (arg === '--tap' && at + 1 < args.length ? [args[at + 1]] : [])).map((text) => {
  const match = /^([0-9.]+),([0-9.]+)@([0-9]+)$/.exec(text);
  if (!match) { console.error(`--tap 要写成 横,纵@第几秒，比如 0.05,0.87@8：${text}`); process.exit(2); }
  return { x: Number(match[1]), y: Number(match[2]), second: Number(match[3]) };
});
const dragSpec = option('drag', '');
const drag = (() => {
  if (!dragSpec) return null;
  const match = /^([0-9.]+),([0-9.]+)-([0-9.]+),([0-9.]+)@([0-9]+)-([0-9]+)(?:\/([0-9.]+))?$/.exec(dragSpec);
  if (!match) { console.error(`--drag 要写成 横,纵-横,纵@从第几秒-到第几秒[/隔几秒]，比如 0.7,0.5-0.3,0.5@8-60/0.5：${dragSpec}`); process.exit(2); }
  const [x1, y1, x2, y2, from, to] = match.slice(1, 7).map(Number);
  const every = match[7] ? Number(match[7]) : 0.5;
  if (!(to > from) || !(every >= 0.2)) { console.error('--drag：到的那一秒要比从的大，间隔不小于 0.2 秒'); process.exit(2); }
  return { from: { x: x1, y: y1 }, to: { x: x2, y: y2 }, start: from, end: to, every, done: 0, skipped: 0 };
})();
const resizes = args.flatMap((arg, at) => (arg === '--resize' && at + 1 < args.length ? [args[at + 1]] : [])).map((text) => {
  const match = /^([0-9]+)x([0-9]+)@([0-9]+)$/.exec(text);
  if (!match) { console.error(`--resize 要写成 宽x高@第几秒，比如 1600x900@25：${text}`); process.exit(2); }
  return { width: Number(match[1]), height: Number(match[2]), second: Number(match[3]) };
});
const reloads = args.flatMap((arg, at) => (arg === '--reload' && at + 1 < args.length ? [args[at + 1]] : [])).map((text) => {
  if (!/^[0-9]+$/.test(text)) { console.error(`--reload 要写成第几秒，比如 --reload 20：${text}`); process.exit(2); }
  return { second: Number(text) };
});
const recordPath = option('record', '');
const wantSound = args.includes('--sound');
const silentAt = Number(option('silent-at', '0'));
const windowSize = /^([0-9]+)x([0-9]+)$/.exec(option('window', ''));
if (args.includes('--window') && !windowSize) { console.error('--window 要写成 宽x高，比如 1920x1080'); process.exit(2); }
mkdirSync(out, { recursive: true });

/** 本机的一段「线」：来的连接原样转给接收端；`goSilent()` 之后已有的连接两头都不关、字节不再收也不再转，新来的照常通。 */
async function startLine(target) {
  const pairs = new Set();
  const listener = createTCPServer((client) => {
    const pair = { client, upstream: connectTCP(Number(target.port || 80), target.hostname), silent: false };
    pairs.add(pair);
    client.on('error', () => {});
    pair.upstream.on('error', () => {});
    // 哑掉之后观众那头关了也不去动接收端这一头：对接收端来说这位观众是「没了」，不是「走了」。
    client.on('close', () => { if (!pair.silent) { pair.upstream.destroy(); pairs.delete(pair); } });
    pair.upstream.on('close', () => { if (!pair.silent) client.destroy(); });
    client.on('data', (chunk) => { if (!pair.silent) pair.upstream.write(chunk); });
    pair.upstream.on('data', (chunk) => { if (!pair.silent) client.write(chunk); });
  });
  await new Promise((resolve) => listener.listen(0, '127.0.0.1', resolve));
  return {
    port: listener.address().port,
    // 哑掉 = 两头的字节都不再读、不再转：对接收端来说这位观众收不动了（发送窗口会满），和观众那头没了一个样。
    goSilent() { for (const pair of pairs) { pair.silent = true; pair.client.pause(); pair.upstream.pause(); } },
    stop() {
      for (const pair of pairs) { pair.client.destroy(); pair.upstream.destroy(); }
      listener.close();
    },
  };
}
const line = silentAt > 0 ? await startLine(new URL(url)) : null;
const viewerURL = new URL(url);
// 只是来看的观众不替用户定画面多大（见文件头）。
if (!args.includes('--follows') && !viewerURL.searchParams.has('follow')) viewerURL.searchParams.set('follow', '0');
const pageURL = line ? Object.assign(viewerURL, { hostname: '127.0.0.1', port: String(line.port) }).href : viewerURL.href;
let drill = null;

const READ = `(function(){
  var s = window.__castlink && window.__castlink.stats();
  if (!s) return null;
  return {
    page: s.page || '', ws: s.ws, connects: s.connects, abandoned: s.abandoned || 0, decoder: s.decoder, codec: (s.format && s.format.codec) || '',
    secure: !!s.secure, haveVideo: !!s.haveVideo, framesIn: s.framesIn, framesShown: s.framesShown,
    // 页面自己数的「按帧到的间隔，屏上最多画得下几帧」：老一点的页面不报。
    fit: typeof s.fit === 'number' ? s.fit : null,
    width: s.width, height: s.height, status: s.status || '', card: s.card || '', end: s.end,
    audio: s.audio || 'none', audioPlayed: s.audioPlayed || 0, audioSkipped: s.audioSkipped || 0,
    audioAhead: s.audioAhead || 0, lag: s.decoder === 'mse' ? (s.lag || 0) : null, playbackRate: s.playbackRate,
    // 声音放空过几次、各路现在留多少余量：老一点的页面不报这两项。
    audioGaps: typeof s.audioGaps === 'number' ? s.audioGaps : null,
    audioRoom: s.audioRoom ? Math.max(0.04, ...Object.keys(s.audioRoom).map(function (k) { return s.audioRoom[k]; })) : null,
    errors: (s.errors || []).slice(-3),
  };
})()`;

const chrome = await launchChrome({ port });
let code = 2;
try {
  const page = await chrome.newPage();
  let recordFile = null, recorded = 0;
  if (recordPath) {
    recordFile = openSync(recordPath, 'w');
    page.on('Network.webSocketFrameReceived', (params) => {
      if (params.response.opcode !== 2 || recordFile === null) return;
      const payload = Buffer.from(params.response.payloadData, 'base64');
      const head = Buffer.alloc(12);
      head.writeUInt32BE(payload.length, 0);
      head.writeDoubleBE(Date.now(), 4);
      writeSync(recordFile, head);
      writeSync(recordFile, payload);
      recorded += 1;
    });
    await page.send('Network.enable');
  }
  if (windowSize) {
    await page.send('Emulation.setDeviceMetricsOverride', {
      width: Number(windowSize[1]), height: Number(windowSize[2]), deviceScaleFactor: 1, mobile: false,
    });
  }
  await page.goto(pageURL);
  const samples = [];
  let shotFirst = false;
  let previous = null;
  // 最近一次读到的数：结尾的结论用它（刚刷新过的那一秒 previous 是空的）。
  let lastSeen = null;
  let soundUnlocked = false;
  // 当「该听的那位」时：每 50 毫秒看一眼，记下连接、画面尺寸、卡片的每一次变化。
  const changes = [];
  let watching = args.includes('--follows');
  const watcher = watching ? (async () => {
    const started = Date.now();
    let before = '';
    while (watching) {
      try {
        const s = await page.eval('(function(){ var s = window.__castlink && window.__castlink.stats(); return s ? { ws: s.ws, connects: s.connects, size: s.width + "x" + s.height, card: s.card || "" } : null; })()');
        if (s) {
          const key = JSON.stringify(s);
          if (key !== before && changes.length < 400) { changes.push({ at: Date.now() - started, ...s }); before = key; }
        }
      } catch (error) { /* 页面正在重新载入之类：下一眼再看 */ }
      await sleep(50);
    }
  })() : null;
  // 拖：到点起一个并行的循环，隔一会儿拖一下，来回拖。
  const dragging = drag ? (async () => {
    const started = Date.now();
    await sleep(drag.start * 1000);
    let forward = true;
    while (Date.now() - started < drag.end * 1000) {
      const began = Date.now();
      try {
        const area = await page.eval('window.__castlink && window.__castlink.stats().content');
        if (area) {
          const a = forward ? drag.from : drag.to, b = forward ? drag.to : drag.from;
          const at = (p) => ({ x: area.l + p.x * area.w, y: area.t + p.y * area.h });
          const [p, q] = [at(a), at(b)];
          await page.mouse('mousePressed', p.x, p.y, 1);
          for (let step = 1; step <= 6; step++) {
            await sleep(20);
            await page.mouse('mouseMoved', p.x + (q.x - p.x) * step / 6, p.y + (q.y - p.y) * step / 6, 1);
          }
          await page.mouse('mouseReleased', q.x, q.y, 0);
          drag.done++; forward = !forward;
        } else { drag.skipped++; }
      } catch (error) { drag.skipped++; }
      await sleep(Math.max(0, drag.every * 1000 - (Date.now() - began)));
    }
  })() : null;
  for (let second = 1; second <= seconds; second++) {
    await sleep(1000);
    let now = null;
    try { now = await page.eval(READ); } catch (error) { now = { error: String(error).slice(0, 200) }; }
    samples.push({ second, ...now });
    if (now && !now.error) lastSeen = now;
    if (!now || now.error) {
      console.log(`${String(second).padStart(3)}s  页面还没起来${now && now.error ? '：' + now.error : ''}`);
      continue;
    }
    const inRate = previous ? now.framesIn - previous.framesIn : now.framesIn;
    const shownRate = previous ? now.framesShown - previous.framesShown : now.framesShown;
    console.log(
      `${String(second).padStart(3)}s  连接=${now.ws === 1 ? '通' : '没通(' + now.ws + ')'}  解码=${now.decoder || '-'}/${now.codec || '-'}` +
      `  收 ${now.framesIn}（+${inRate}）` +
      (now.fit === null ? '' : `  画得下 ${now.fit}（+${now.fit - (previous && previous.fit !== null ? previous.fit : 0)}）`) +
      `  上屏 ${now.framesShown}（+${shownRate}）  画面 ${now.width || 0}x${now.height || 0}` +
      (now.connects > 1 ? `  第 ${now.connects} 条连接${now.abandoned ? `（撇开过 ${now.abandoned} 条）` : ''}` : '') +
      (now.audioPlayed || now.audioSkipped
        ? `  声音 ${now.audio}：放 ${now.audioPlayed}（+${now.audioPlayed - (previous ? previous.audioPlayed : 0)}）没放 ${now.audioSkipped}` +
          (now.audio === 'running' ? `，排到 ${Math.round(now.audioAhead * 1000)} 毫秒之后` : '') +
          (now.audioGaps ? `，断过 ${now.audioGaps} 次（余量 ${Math.round(now.audioRoom * 1000)} 毫秒）` : '')
        : '') +
      (now.lag !== null && now.haveVideo ? `  画面落后 ${Math.round(now.lag * 1000)} 毫秒` : '') +
      (now.status ? `  状态栏「${now.status.slice(0, 60)}」` : '') + (now.card ? `  卡片「${now.card.slice(0, 40)}」` : '') +
      (now.errors && now.errors.length ? `  出错 ${JSON.stringify(now.errors).slice(0, 120)}` : ''));
    // 声音来了、浏览器没放行（没人点过页面）：替用户点一下页面上那颗「开启声音」。
    if (wantSound && !soundUnlocked && now.audioSkipped > 0 && now.audio !== 'running') {
      soundUnlocked = true;
      await page.send('Runtime.evaluate', { expression: "document.getElementById('snd').click()", userGesture: true });
      console.log('     声音来了、浏览器没放行：点了一下页面上的「开启声音」');
    }
    if (!shotFirst && now.haveVideo && now.framesShown > 0) {
      await page.screenshot(join(out, 'first.png'));
      shotFirst = true;
    }
    if (line && second === silentAt && !drill) {
      // 把线掐哑，然后盯着页面：多久撇开那条连接、多久连上新的、多久重新收到画面。最多盯 15 秒，
      // 这一段里每秒一行的读数停着。
      drill = { second, before: { connects: now.connects, abandoned: now.abandoned, framesIn: now.framesIn } };
      const silenced = Date.now();
      line.goSilent();
      console.log(`     第 ${second} 秒：把这位观众的连接掐哑了（两头都没关）`);
      while (Date.now() - silenced < 15000 && drill.pictureAfter === undefined) {
        await sleep(50);
        let seen = null;
        try { seen = await page.eval(READ); } catch { continue; }
        if (!seen) continue;
        const waited = Date.now() - silenced;
        if (drill.noticedAfter === undefined && seen.abandoned > drill.before.abandoned) drill.noticedAfter = waited;
        if (drill.reconnectedAfter === undefined && seen.connects > drill.before.connects && seen.ws === 1) {
          drill.reconnectedAfter = waited;
          // 掐哑之前那条连接上还在来的帧不算：从连上新的那一刻的帧数往后数。
          drill.framesAtReconnect = seen.framesIn;
        } else if (drill.reconnectedAfter !== undefined && seen.framesIn > drill.framesAtReconnect) {
          drill.pictureAfter = waited;
        }
        now = seen;
      }
      drill.watched = Date.now() - silenced;
      const said = (value, what) => (value === undefined ? `没有${what}` : `${(value / 1000).toFixed(1)} 秒后${what}`);
      console.log(
        `     掐哑之后：${said(drill.noticedAfter, '撇开了那条连接')}，${said(drill.reconnectedAfter, '连上新的')}，` +
        `${said(drill.pictureAfter, '重新收到画面')}（盯了 ${(drill.watched / 1000).toFixed(1)} 秒）`);
      samples.push({ second, drill });
    }
    for (const resize of resizes) {
      if (resize.second !== second) continue;
      await page.send('Emulation.setDeviceMetricsOverride', {
        width: resize.width, height: resize.height, deviceScaleFactor: 1, mobile: false,
      });
      console.log(`     窗口改成 ${resize.width}x${resize.height}`);
      samples.push({ second, resizedTo: `${resize.width}x${resize.height}` });
    }
    for (const [index, tap] of taps.entries()) {
      if (tap.second !== second) continue;
      if (!now.width || !now.height) { console.log(`     第 ${index + 1} 下没点：还没有画面`); continue; }
      // 画面在窗口里摆在哪儿问页面自己（窗口比画面大时它一比一摆在中间、不拉大，自己算会算错）。
      const area = await page.eval('window.__castlink.stats().content');
      if (!area) { console.log(`     第 ${index + 1} 下没点：页面还没摆好画面`); continue; }
      const point = { x: area.l + tap.x * area.w, y: area.t + tap.y * area.h };
      await page.screenshot(join(out, `tap${index + 1}-before.png`));
      // 点下去之后多久来了新画面：点之前画面是静的才算数（本来就在动的话，分不清新来的帧是不是这一下引出来的）。
      const quiet = previous && previous.framesIn === now.framesIn;
      const COUNTS = '(function(){ var s = window.__castlink.stats(); return { in: s.framesIn, shown: s.framesShown }; })()';
      const before = await page.eval(COUNTS);
      const pressed = Date.now();
      await page.mouse('mousePressed', point.x, point.y, 1);
      await sleep(60);
      await page.mouse('mouseReleased', point.x, point.y, 0);
      let arrivedAfter = null, shownAfter = null;
      while (Date.now() - pressed < 1500 && shownAfter === null) {
        const counts = await page.eval(COUNTS);
        if (arrivedAfter === null && counts.in > before.in) arrivedAfter = Date.now() - pressed;
        if (counts.shown > before.shown) shownAfter = Date.now() - pressed;
        await sleep(8);
      }
      await sleep(Math.max(0, 1500 - (Date.now() - pressed)));
      await page.screenshot(join(out, `tap${index + 1}-after.png`));
      const answered = arrivedAfter === null ? '1.5 秒里没有新画面'
        : `按下后 ${arrivedAfter} 毫秒来了新画面` + (shownAfter === null ? '' : `、${shownAfter} 毫秒上屏`) +
          (quiet ? '' : '（点之前画面本来就在动，这两个数不算数）');
      console.log(
        `     第 ${index + 1} 下：点在画面的 (${tap.x}, ${tap.y})，页面坐标 (${Math.round(point.x)}, ${Math.round(point.y)})；${answered}；` +
        `前后截图 ${join(out, `tap${index + 1}-before.png`)}、${join(out, `tap${index + 1}-after.png`)}`);
      samples.push({ second, tap: index + 1, quiet, arrivedAfter, shownAfter });
    }
    for (const [index, reload] of reloads.entries()) {
      if (reload.second !== second) continue;
      // 刷新，然后盯着新载入的那一页多久重新出画面（最多 8 秒；这一段里每秒一行的读数停着）。旧的那一页先做个
      // 记号：刷新发出去之后它还活一小会儿，不能把它的画面当成新页面的。
      const began = Date.now();
      try { await page.eval('window.__leaving = true'); } catch { /* 页面本来就没起来 */ }
      await page.send('Page.reload');
      reload.shownAfter = null;
      while (Date.now() - began < 8000 && reload.shownAfter === null) {
        await sleep(20);
        let seen = null;
        try {
          seen = await page.eval('(function(){ var s = !window.__leaving && window.__castlink && window.__castlink.stats(); return s ? { have: !!s.haveVideo, shown: s.framesShown } : null; })()');
        } catch { continue; }
        if (seen && seen.have && seen.shown > 0) reload.shownAfter = Date.now() - began;
      }
      console.log(`     第 ${index + 1} 次刷新：` + (reload.shownAfter === null ? '8 秒里没有重新出画面' : `${reload.shownAfter} 毫秒后重新出画面`));
      samples.push({ second, reload: index + 1, shownAfter: reload.shownAfter });
      // 新载入的页面从零数起：下一秒那一行的「+」从零算。
      now = null;
    }
    previous = now;
  }
  if (watcher) {
    watching = false;
    await watcher;
    console.log('变化（打开页面之后多少秒：连接 / 第几条 / 画面 / 卡片）：');
    for (const change of changes) {
      console.log(`  +${(change.at / 1000).toFixed(2)}s  ${change.ws === 1 ? '通' : '没通'} / 第 ${change.connects} 条 / ${change.size} / ${change.card ? '「' + change.card.slice(0, 40) + '」' : '没有卡片'}`);
    }
  }
  if (dragging) {
    await dragging;
    console.log(`拖动：第 ${drag.start} 到 ${drag.end} 秒，每 ${drag.every} 秒一回，拖了 ${drag.done} 回` + (drag.skipped ? `，${drag.skipped} 回没拖成（还没有画面）` : ''));
  }
  await page.screenshot(join(out, 'last.png'));
  if (recordFile !== null) {
    const file = recordFile;
    recordFile = null;
    closeSync(file);
    console.log(`存下了 ${recorded} 条二进制消息：${recordPath}`);
  }
  writeFileSync(join(out, 'stats.json'), JSON.stringify({ url: pageURL, drag, changes, samples, console: page.console.slice(-80), exceptions: page.exceptions }, null, 1));
  const last = previous || lastSeen;
  if (!last) {
    console.log(`结论：页面没打开（${url}）——地址不通，或者这台机器不在接收端收的网段里。截图在 ${out}`);
    code = 2;
  } else if (last.framesShown > 0) {
    console.log(
      `结论：出画面了——${seconds} 秒里收到 ${last.framesIn} 帧、` + (last.fit === null ? '' : `画得下 ${last.fit} 帧、`) +
      `上屏 ${last.framesShown} 帧，解码 ${last.decoder}/${last.codec || '-'}，` +
      `画面 ${last.width}x${last.height}。截图：${join(out, 'first.png')}、${join(out, 'last.png')}`);
    code = 0;
  } else {
    const everConnected = samples.some((sample) => sample.ws === 1);
    const how = last.ws === 1 ? '连着' : everConnected ? '连上过、现在断了' : `一直没连上（ws=${last.ws}）`;
    console.log(
      `结论：页面${how}，收到 ${last.framesIn} 帧，一帧都没上屏（解码 ${last.decoder || '-'}/${last.codec || '-'}）` +
      (last.card ? `；页面上最后写着「${last.card.slice(0, 60)}」` : '') + `。截图：${join(out, 'last.png')}`);
    code = 1;
  }
  if (last && last.connects > 1) {
    console.log(`连接：一共连了 ${last.connects} 次` + (last.abandoned ? `，其中 ${last.abandoned} 次是页面发现对面没回音、自己撇开重连的` : ''));
  }
  if (reloads.length) {
    console.log('刷新：' + reloads.map((reload, index) => `第 ${index + 1} 次（第 ${reload.second} 秒）` +
      (reload.shownAfter === undefined ? '没做' : reload.shownAfter === null ? '8 秒里没有重新出画面' : `${reload.shownAfter} 毫秒重新出画面`)).join('；'));
  }
  // 结束时没连着：对面是说过收场再断的（页面写「已结束」那一类），还是没打招呼就没了（页面写「连接中断」那一类）。
  if (last && last.ws !== 1) {
    console.log('收场：结束时页面没连着，' + (last.end ? `对面说过收场（${last.end}）` : '对面没说过收场') +
      (last.card ? `，卡片上写着「${last.card.slice(0, 60)}」` : '，页面上没有卡片'));
  }
  // 对面发来的是哪一版页面（页面改一个字这个记号就变）：对着真手机时用来认「装上去的是不是新页面」。
  if (last) console.log(`页面：${last.page ? '版本 ' + last.page : '不报版本（比带版本记号的那一版早）'}`);
  if (line) {
    const seconds = (value) => (value / 1000).toFixed(1);
    console.log(
      !drill ? `断线演练：没做——没等到第 ${silentAt} 秒，或者那时页面还没起来`
        : drill.pictureAfter !== undefined
          ? `断线演练：第 ${drill.second} 秒把连接掐哑，页面 ${seconds(drill.noticedAfter ?? drill.reconnectedAfter ?? 0)} 秒后撇开它、` +
            `${seconds(drill.reconnectedAfter ?? 0)} 秒后连上新的、${seconds(drill.pictureAfter)} 秒后重新收到画面`
          : `断线演练：第 ${drill.second} 秒把连接掐哑，${seconds(drill.watched)} 秒里` +
            (drill.noticedAfter === undefined ? '页面没有撇开那条连接' : '页面撇开了那条连接，但没有重新收到画面'));
  }
  if (last) {
    console.log(
      last.audioPlayed ? `声音：排播了 ${last.audioPlayed} 包（没放的 ${last.audioSkipped} 包），最后的状态 ${last.audio}`
        : last.audioSkipped ? `声音：来了 ${last.audioSkipped} 包，一包都没放（浏览器没放行，状态 ${last.audio}；加 --sound 替用户点一下）`
          : '声音：这段时间里没有声音送来');
  }
  // 声音和画面各在到达之后多久才出：声音是「排到多久之后放」，画面（MSE）是「播放头落后最新一帧多少」。
  // 两个数的差是「到了页面之后」声音比画面晚多少（不含声卡出声、屏幕出画各自的那一点延迟）。只取声音在放的
  // 那几秒。成批来的声音在发出来之前已经在手机那头攒了最多一批的时间（约 0.4 秒），这里量不到——所以对着
  // 真手机，声音实际比画面晚的是这个差再加 0 到 0.4 秒。
  const sounding = samples.filter((sample, index) => {
    const before = samples.slice(0, index).reverse().find((earlier) => earlier.audioPlayed !== undefined);
    return sample.audio === 'running' && before && sample.audioPlayed > before.audioPlayed;
  });
  if (sounding.length >= 3) {
    const median = (values) => [...values].sort((a, b) => a - b)[values.length >> 1];
    const ahead = sounding.map((sample) => sample.audioAhead * 1000);
    const lags = sounding.filter((sample) => sample.lag !== null).map((sample) => sample.lag * 1000);
    const skippedWhileRunning = sounding[sounding.length - 1].audioSkipped - sounding[0].audioSkipped;
    console.log(
      `声画（页面里量的，${sounding.length} 秒）：声音排到到达之后中位 ${Math.round(median(ahead))} 毫秒才放` +
      `（最小 ${Math.round(Math.min(...ahead))}、最大 ${Math.round(Math.max(...ahead))}）` +
      (lags.length ? `；画面落后最新一帧中位 ${Math.round(median(lags))} 毫秒` +
        `——到了页面之后声音比画面晚约 ${Math.round(median(ahead) - median(lags))} 毫秒（成批来的声音另有发出前攒批的 0–0.4 秒，这里量不到）`
        : '；画面走 WebCodecs，到了就画') +
      `；放着的这段里丢了 ${skippedWhileRunning} 包` +
      (last.audioGaps === null ? '；断没断过这一版页面不报'
        : `，断了 ${last.audioGaps} 次（放空了又接上；余量现在 ${Math.round(last.audioRoom * 1000)} 毫秒）`));
  }
  if (page.exceptions.length) console.log(`页面里的异常 ${page.exceptions.length} 条，头一条：${page.exceptions[0].slice(0, 200)}`);
} finally {
  await chrome.close();
  if (line) line.stop();
}
process.exit(code);
