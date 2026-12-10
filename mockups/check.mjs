// 界面原型自检：真 Chrome（无头）打开 mockups/index.html，核对状态机与 CastController 等的语义一致、
// 点一遍主要交互、出几张截图。不依赖 puppeteer，复用 Tools/browser-e2e/cdp.mjs。
// 用法：node mockups/check.mjs [截图目录]   （默认放到系统临时目录）
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { launchChrome, sleep } from '../Tools/browser-e2e/cdp.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const shots = process.argv[2] ?? join(tmpdir(), 'castlink-ui-shots');
mkdirSync(shots, { recursive: true });

const failures = [];
let checks = 0;
const check = (ok, what, extra = '') => { checks += 1; if (!ok) failures.push(`${what}${extra ? ` —— ${extra}` : ''}`); };
const soft = async (promise) => { checks += 1; try { return await promise; } catch (error) { failures.push(String(error.message ?? error)); return null; } };

// 一段源码里 `declaration` 后面的那个对象字面量：同一个对象里写了两遍的键（带着从外到里的路径）。JavaScript 不拦这种
// 写法，后一个悄悄盖掉前一个，运行起来的对象里看不出来，只能读源码。认得的写法够文案表用：三种引号的字符串
// （模板里的 ${}）、数组、嵌套的对象、箭头函数、注释；碰到认不得的键就抛错，不装作扫过了
const duplicateKeysIn = (source, declaration) => {
  let i = source.indexOf(declaration);
  if (i < 0) throw new Error(`没找到「${declaration}」`);
  i += declaration.length;
  const found = [];
  const skipSpace = () => {
    for (;;) {
      if (/\s/.test(source[i] ?? '')) i += 1;
      else if (source.startsWith('//', i)) { const end = source.indexOf('\n', i); i = end < 0 ? source.length : end; }
      else if (source.startsWith('/*', i)) { const end = source.indexOf('*/', i + 2); i = end < 0 ? source.length : end + 2; }
      else return;
    }
  };
  const skipString = (path) => {
    const quote = source[i];
    i += 1;
    while (i < source.length && source[i] !== quote) {
      if (source[i] === '\\') i += 2;
      else if (quote === '`' && source.startsWith('${', i)) { i += 2; skipUntil('}', path); }
      else i += 1;
    }
    i += 1;
  };
  // 函数体：只配平花括号，里面是语句，不当成键来数
  const skipBlock = (path) => {
    i += 1;
    for (;;) {
      skipSpace();
      if (i >= source.length) throw new Error(`函数体没有收尾：${path.join('.')}`);
      if (source[i] === '}') { i += 1; return; }
      if (source[i] === '{') skipBlock(path);
      else if ("'\"`".includes(source[i])) skipString(path);
      else i += 1;
    }
  };
  const skipToken = (path) => {
    const c = source[i];
    if ("'\"`".includes(c)) skipString(path);
    else if (c === '(') { i += 1; skipUntil(')', path); }
    else if (c === '[') { i += 1; skipUntil(']', path); }
    else if (c === '{') object(path);
    else if (source.startsWith('=>', i)) { i += 2; skipSpace(); if (source[i] === '{') skipBlock(path); }
    else i += 1;
  };
  const skipUntil = (close, path) => {
    for (;;) {
      skipSpace();
      if (i >= source.length) throw new Error(`没等到「${close}」：${path.join('.')}`);
      if (source[i] === close) { i += 1; return; }
      skipToken(path);
    }
  };
  const value = (path) => {
    for (;;) {
      skipSpace();
      if (i >= source.length || ',}])'.includes(source[i])) return;
      skipToken(path);
    }
  };
  const object = (path) => {
    i += 1;
    const seen = new Set();
    for (;;) {
      skipSpace();
      if (i >= source.length) throw new Error(`对象没有收尾：${path.join('.')}`);
      if (source[i] === '}') { i += 1; return; }
      if (source[i] === ',') { i += 1; continue; }
      if (source.startsWith('...', i)) { i += 3; value(path); continue; }
      let key = null;
      if (source[i] === "'" || source[i] === '"') { const from = i; skipString(path); key = source.slice(from + 1, i - 1); }
      else if (source[i] === '[') { i += 1; skipUntil(']', path); }
      else {
        key = /^[\w$]+/.exec(source.slice(i, i + 200))?.[0] ?? null;
        if (key === null) throw new Error(`认不得的键（在 ${path.join('.') || '最外层'} 里）：${source.slice(i, i + 40)}`);
        i += key.length;
      }
      if (key !== null) {
        if (seen.has(key)) found.push([...path, key].join('.'));
        seen.add(key);
      }
      skipSpace();
      if (source[i] === ':') { i += 1; value(key === null ? path : [...path, key]); }
      else if (source[i] !== ',' && source[i] !== '}') throw new Error(`键后面不是冒号（${[...path, key ?? '[…]'].join('.')}）：${source.slice(i, i + 40)}`);
    }
  };
  if (source[i] !== '{') throw new Error(`「${declaration}」后面不是对象`);
  object([]);
  return found;
};

const chrome = await launchChrome({ port: Number(process.env.CDP_PORT ?? 9334) });
try {
  const page = await chrome.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1500, height: 1000, deviceScaleFactor: 1, mobile: false });
  await page.goto(`file://${root}/mockups/index.html`);
  await page.waitFor(`document.querySelector('#ios-main .content') !== null`, { what: '原型渲染出来' });

  // ---------- 1. 状态机语义（每个场景一台独立仿真手机，时间只由 advance 推） ----------
  const semantic = await page.eval(`(() => {
    const out = {};
    const P = (preset, opts = {}) => { const p = new Proto(opts); p.applyPreset(preset); return p; };
    const phase = (p) => p.snap.session?.phase;
    const zh = copyOf('zh'), en = copyOf('en');
    let p;
    // 只找设置里选定的那一种投屏协议，默认 EasyConn；换协议只找新的那一种，投着的时候不理会
    p = P('first'); out.first = { rows: p.snap.receivers.rows.length, issues: Object.keys(p.snap.receivers.issues), sinks: p.sinks };
    p = P('list'); out.list = p.snap.receivers.rows.map((r) => displayName(r.peer, zh));
    p.act('protocol', { id: 'carlife' }, zh); p.advance(800);
    out.carlife = p.snap.receivers.rows.map((r) => displayName(r.peer, zh));
    out.carlifeEn = p.snap.receivers.rows.map((r) => displayName(r.peer, en));
    p.act('protocol', { id: 'browser.receiver' }, zh); p.advance(800);
    out.browserRows = p.snap.receivers.rows.map((r) => r.peer.sinkID);
    p = P('streaming'); p.act('protocol', { id: 'carlife' }, zh);
    out.lockedWhileCasting = { protocol: protocolOf(p), phase: phase(p)?.kind };
    // CarLife「自动发现」：有一台 CarLife 车机在就连它；一台都没有，握手超时后失败、标题不点名、可以重试
    p = P('list'); p.act('protocol', { id: 'carlife' }, zh); p.advance(800);
    p.cast(p.snap.receivers.rows.find((r) => r.peer.id === 'carlife:auto')); p.advance(2500);
    out.carlifeAuto = { phase: phase(p)?.kind, format: phase(p)?.format && (phase(p).format.width + 'x' + phase(p).format.height), header: p.snap.session && displayName(p.snap.session.peer, zh), audio: p.snap.session?.audio };
    p = P('list'); p.act('protocol', { id: 'carlife' }, zh); p.world.cars.carlifeCar.online = false; p.boot(); p.startDiscovery(); p.advance(600);
    p.cast(p.snap.receivers.rows.find((r) => r.peer.id === 'carlife:auto')); p.advance(16000);
    out.carlifeAutoNone = { failure: p.snap.lastFailure && [p.snap.lastFailure.stage, p.snap.lastFailure.reason], title: p.snap.lastFailure && failureView(p.snap.lastFailure, p.snap.failedPeer, zh).title, retry: !!p.retryTarget()?.row };
    p = P('permission'); out.permission = p.snap.receivers.issues;
    p = P('auto'); p.advance(4000); out.auto = { phase: phase(p)?.kind, peer: p.snap.session?.peer.id, lastUsed: p.snap.receivers.rows.find((r) => r.isLastUsed)?.peer.name };
    p = P('connecting'); out.connecting = phase(p)?.kind;
    p = P('starting'); out.starting = phase(p) && { kind: phase(p).kind, width: phase(p).format?.width, fps: phase(p).format?.fps, source: p.snap.session.source };
    p = P('streaming'); out.streaming = { kind: phase(p)?.kind, history: p.ui.history.length, fps: p.snap.session.throughput.framesPerSecond, reconnects: p.snap.session.reconnects, remembered: p.snap.lastReceiver?.name, source: p.snap.session.source };
    p = P('reconnecting'); out.reconnecting = clone(phase(p)); p.advance(12000); out.reconnected = { kind: phase(p)?.kind, reconnects: p.snap.session?.reconnects, failure: p.snap.lastFailure };
    p = P('waiting'); out.waiting = phase(p)?.kind; p.setLink(true); p.advance(2500); out.waitingRecovered = { kind: phase(p)?.kind, reconnects: p.snap.session?.reconnects };
    p = P('giveup'); out.giveup = { session: p.snap.session, failure: p.snap.lastFailure, cause: p.snap.lastEnding?.cause };
    for (const f of ['fail-unreachable', 'fail-timeout', 'fail-reject', 'fail-notactivated', 'fail-garbage', 'fail-format', 'fail-encoder', 'fail-content', 'fail-noreverse', 'fail-portinuse']) {
      p = P(f); out[f] = p.snap.lastFailure && [p.snap.lastFailure.stage, p.snap.lastFailure.reason, p.snap.session === null, p.snap.lastReceiver];
    }
    p = P('fail-noreverse'); out.noReverseCopy = [failureView(p.snap.lastFailure, p.snap.failedPeer, zh).title, reasonText(p.snap.lastFailure.reason, zh)[1]];
    p = P('fail-portinuse'); out.portInUseCopy = reasonText(p.snap.lastFailure.reason, zh)[1];
    // 声音
    p = P('streaming', { apiNext: true });
    const audioSteps = [p.snap.session.audio];
    p.carTakesAudio(); audioSteps.push(p.snap.session.audio);
    p.advance(30000); audioSteps.push(p.snap.session.audio);
    p.phonePlaysAgain(); audioSteps.push(p.snap.session.audio);
    p.act('toggle-audio', {}, zh); audioSteps.push(p.snap.session.audio, p.snap.settings.sendsAudio);
    p.act('toggle-audio', {}, zh); audioSteps.push(p.snap.session.audio);
    out.audioSteps = audioSteps;
    p.carTakesAudio(); p.interrupt(); out.audioReconnecting = p.snap.session.audio; p.advance(8000); out.audioAfterReconnect = [phase(p)?.kind, p.snap.session.audio];
    p = P('streaming'); out.audioNow = p.snap.session.audio;
    p = P('list', { apiNext: true }); p.act('protocol', { id: 'carlife' }, zh); p.advance(800);
    p.cast(p.snap.receivers.rows.find((r) => r.peer.sinkID === 'carlife' && r.peer.id !== 'carlife:auto')); p.advance(3000);
    out.audioCarLife = [phase(p)?.kind, p.snap.session?.audio];
    p.carTakesAudio(); out.audioCarLifeRadio = p.snap.session?.audio;
    p = P('browser'); out.browser = { kind: phase(p)?.kind, sink: p.snap.session?.peer.sinkID, width: phase(p)?.format?.width, viewers: p.snap.session.viewers ?? null, source: p.snap.session.source };
    p = P('browser', { apiNext: true }); out.browserNext = { viewers: p.snap.session.viewers, source: p.snap.session.source };
    p = new Proto(); p.store.settings.resolution = 'hd720'; p.store.settings.receiverProtocol = 'browser.receiver'; p.boot(); p.startDiscovery(); p.advance(300);
    p.cast(p.snap.receivers.rows.find((r) => r.peer.sinkID === 'browser.receiver')); p.advance(1500);
    out.resLimit = phase(p)?.format && [phase(p).format.width, phase(p).format.height];
    // 最大的一档（3840 × 2160）也只是上限：浏览器自己要 1920 × 1080，选了它也不放大；比它大的缩进去；尺寸由车机定的不管
    p = new Proto(); p.store.settings.resolution = 'uhd2160'; p.store.settings.receiverProtocol = 'browser.receiver'; p.boot(); p.startDiscovery(); p.advance(300);
    p.cast(p.snap.receivers.rows.find((r) => r.peer.sinkID === 'browser.receiver')); p.advance(1500);
    out.resLargest = phase(p)?.format && [phase(p).format.width, phase(p).format.height];
    const largest = { resolution: 'uhd2160', maxFps: 60 };
    out.resBoxes = [p.limit({ width: 7680, height: 4320, fps: 30 }, largest, true), p.limit({ width: 5120, height: 1440, fps: 30 }, largest, true), p.limit({ width: 7680, height: 4320, fps: 30 }, largest, false)]
      .map((f) => [f.width, f.height]);
    // 手动地址校验（与 cast(toHost:port:via:) 同序：协议 → 地址 → 端口）
    p = P('list');
    out.manual = [
      p.castManual('', '1', 'easyconn.reverse'), p.castManual('a b', '1', 'easyconn.reverse'), p.castManual('a/b', '1', 'easyconn.reverse'),
      p.castManual('x', '0', 'easyconn.reverse'), p.castManual('x', '65536', 'easyconn.reverse'), p.castManual('x', 'abc', 'easyconn.reverse'),
      p.castManual('x', '1', 'nope'), p.castManual('', 'abc', 'nope'),
    ];
    out.manualOK = p.castManual(' fe80::1 ', '10930', 'easyconn.reverse');
    out.manualPeer = p.snap.session?.peer;
    p.advance(3000); out.manualRemembered = p.snap.lastReceiver;
    // 自动连接。人工断开就算数（= CastController.manualDisconnect：点了停止、点了取消、在车机上退出投屏）：之后十分钟之内它
    // 一直在表里、下线又出现都不自动连。只管一直留在前台的那一段：放开是用户自己再点投、满 10 分钟（只看时间，手机换没换网
    // 不看）、从后台回到前台、App 重开
    const KEY = 'easyconn.reverse|HU-0001';
    const kind = (q) => q.snap.session?.phase?.kind ?? null;
    const appear = (q) => { q.world.carNowhere = false; q.world.addresses = 'wifi'; q.refreshLocalAddresses(); q.setCarOnline('headunit', true); q.advance(3000); };
    p = P('auto'); p.advance(4000); p.stopCasting(); p.advance(3000);
    out.afterStop = p.snap.session;
    p.setCarOnline('headunit', false); p.advance(500); p.setCarOnline('headunit', true); p.advance(3000);
    out.afterFlap = p.snap.session;
    // 三种摆法都不连：① 点了「开始投屏」、等的当中点「停止投屏」，车机随后出现；② 说了「未找到车机」之后点「重试」、等的当中
    // 点「停止投屏」，车机随后出现（网是 App 自己请系统换的，车机跟着露面不能因此又投起来）；③ 投着时点「停止投屏」，车机下线
    // 一阵又出现——没满 10 分钟不连，满了那一下才连
    p = P('net-away'); p.world.carNowhere = true; p.act('join-cast', { id: KEY }, zh); p.advance(5000); p.act('join-cancel', {}, zh); appear(p);
    out.stopWhileJoining = [kind(p), p.ui.joining ?? null, p.snap.receivers.rows.length];
    p = P('net-away-not-found'); p.act('join-cast', { id: KEY }, zh); p.advance(5000); p.act('join-cancel', {}, zh); appear(p);
    out.stopWhileRetrying = [kind(p), p.snap.receivers.rows.length];
    out.stopThenGone = [60, 598, 601, 700].map((seconds) => { const q = P('auto'); q.advance(4000); q.act('stop', {}, zh);
      q.setCarOnline('headunit', false); q.advance(seconds * 1000); q.setCarOnline('headunit', true); q.advance(3000); return kind(q); });
    // 它一直在表里：满了 10 分钟也没有「重新出现」那一下，要等重新开始找（界面上重新找、回到前台）
    p = P('auto'); p.advance(4000); p.act('stop', {}, zh); p.advance(700000); out.stoppedAndListed = [kind(p)];
    p.act('search-again', {}, zh); p.advance(3000); out.stoppedAndListed.push(kind(p));
    // 喊停之后切出去一会儿再回来：照常连——「先不自动连」只管一直留在前台的那一段（= openingTheAppLetsGoOfEveryHoldOff）。
    // 在车机上退出投屏之后切出去再回来同一条
    p = P('auto'); p.advance(4000); p.act('stop', {}, zh); p.advance(60000); out.stoppedThenBack = [kind(p)];
    p.foreground(); p.advance(3000); out.stoppedThenBack.push(kind(p), p.manualDisconnect);
    p = P('auto'); p.advance(4000); p.carAsksToStop(); p.advance(60000); out.stoppedThenBack.push(kind(p));
    p.foreground(); p.advance(3000); out.stoppedThenBack.push(kind(p));
    // 在车机上退出投屏和点停止同一条：它下线又出现，十分钟之内不连，满了的那一下连
    out.carStopThenGone = [60, 598, 601].map((seconds) => { const q = P('auto'); q.advance(4000); q.carAsksToStop();
      q.setCarOnline('headunit', false); q.advance(seconds * 1000); q.setCarOnline('headunit', true); q.advance(3000); return kind(q); });
    // 人工断开那一格只在内存里：App 重开（boot）是空的，照常连——没满十分钟的也连
    out.stopThenRelaunch = [60, 601].map((seconds) => { const q = P('auto'); q.advance(4000); q.act('stop', {}, zh); q.advance(seconds * 1000);
      const stored = 'manualDisconnect' in q.store; q.boot(); q.startDiscovery(); q.advance(3000); return [stored, kind(q)]; });
    // 按着不自动连的那几台也只在内存里：回到前台就放开，App 重开是空的
    { let q = P('held-wifi-name'); out.heldLetGo = [Object.keys(q.snap.autoConnectHolds).length, 'autoConnectHolds' in q.store];
      q.foreground(); out.heldLetGo.push(Object.keys(q.snap.autoConnectHolds).length);
      q = P('held-wifi-name'); q.boot(); q.startDiscovery(); q.advance(800); out.heldLetGo.push(Object.keys(q.snap.autoConnectHolds).length); }
    // 「自动连接」从关拨到开：它在表里、没在投，当场连，不等它下一次出现；人工断开之后的十分钟里拨开不连，满了的那一下连
    { let q = P('auto'); q.advance(4000); q.sourceEnded(); q.advance(500); out.switchedOn = [kind(q)];
      q.setCarAutoConnect(false, KEY); q.advance(1000); q.setCarAutoConnect(true, KEY); q.advance(3000); out.switchedOn.push(kind(q));
      q = P('auto'); q.advance(4000); q.act('stop', {}, zh); q.setCarAutoConnect(false, KEY); q.setCarAutoConnect(true, KEY); q.advance(3000); out.switchedOn.push(kind(q));
      q.setCarAutoConnect(false, KEY); q.advance(601000); q.setCarAutoConnect(true, KEY); q.advance(3000); out.switchedOn.push(kind(q)); }
    // 自动连的对象是任何一台用过的、「自动连接」开着的车机，不只是上次用的那一台；没用过的不连（头一回要点一次）
    { let q = P('carlist-bt-off'); q.world.bt = 'allowed'; q.autoArmed = true; q.setCarOnline('wagon', true); q.advance(3000); out.anyUsedCar = [kind(q), q.snap.session?.peer.identity ?? null];
      q = P('carlist-bt-off'); q.world.bt = 'allowed'; q.autoArmed = true; q.setCarOnline('jeep', true); q.advance(3000); out.anyUsedCar.push(kind(q), q.snap.receivers.rows.map((r) => r.peer.identity).join());
      q = P('carlist-bt-off'); q.world.bt = 'allowed'; q.autoArmed = true; q.setCarAutoConnect(false, 'easyconn.reverse|HU-0003'); q.setCarOnline('wagon', true); q.advance(3000); out.anyUsedCar.push(kind(q)); }
    // 用户自己再点投就放开：之后不是用户停的收场，下线再上线照旧连
    p = P('auto'); p.advance(4000); p.act('stop', {}, zh); p.cast(p.snap.receivers.rows[0]); p.advance(3000); p.sourceEnded(); p.advance(500);
    p.setCarOnline('headunit', false); p.advance(500); p.setCarOnline('headunit', true); p.advance(3000); out.castAgainThenFlap = kind(p);
    // 没找到车机收的场（用户点的、没人点停止）：当场重新上膛，车机一出现自己连上；先前点过停止、又点了开始的也一样
    p = P('net-away-not-found'); appear(p); out.notFoundThenAppears = kind(p);
    p = P('net-away'); p.world.carNowhere = true; p.act('join-cast', { id: KEY }, zh); p.advance(5000); p.act('join-cancel', {}, zh);
    p.act('join-cast', { id: KEY }, zh); p.advance(31000); appear(p); out.stopThenStartNotFound = kind(p);
    // 车机没再连回来收的场、它还在表里（多半是留下的旧行）：没有「下线」那一下可等，重新开始找时上膛
    p = P('giveup'); out.gaveUp = [kind(p), p.snap.lastEnding?.cause ?? null]; p.world.cars.headunit.behavior = 'ok'; p.foreground(); p.advance(3000); out.gaveUp.push(kind(p));
    // 换投屏协议再换回来：膛退干净，不自己投
    p = P('auto'); p.advance(4000); p.sourceEnded(); p.act('protocol', { id: 'carlife' }, zh); p.advance(800); p.act('protocol', { id: 'easyconn.reverse' }, zh); p.advance(3000);
    out.protocolBack = [kind(p), p.snap.receivers.rows.some((r) => r.isLastUsed)];
    // 不是用户停的收场（内容源自己结束）：它一直在表里、人留在前台重新找不连；切出去再回来膛重新上、照常连；下线再上线
    // 照旧自动连。这台车机的「自动连接」关着就不连，拨回开再闪一下又连；删掉这台车机之后都不连
    p = P('auto'); p.advance(4000); p.sourceEnded(); p.advance(1000); p.act('search-again', {}, zh); p.advance(3000);
    out.endedByItself = kind(p);
    { const q = P('auto'); q.advance(4000); q.sourceEnded(); q.advance(1000); q.foreground(); q.advance(3000); out.endedThenBack = kind(q); }
    p.setCarAutoConnect(false, KEY);
    p.setCarOnline('headunit', false); p.setCarOnline('headunit', true); p.advance(3000);
    out.autoOff = p.snap.session;
    out.autoOffKept = [p.store.carAutoConnect, p.snap.carAutoConnect, p.snap.lastReceiver?.name ?? null];
    p.setCarAutoConnect(true, KEY);
    out.autoOnAgain = p.store.carAutoConnect;
    p.setCarOnline('headunit', false); p.setCarOnline('headunit', true); p.advance(3000);
    out.autoOnFlap = kind(p);
    p.sourceEnded(); p.advance(500);
    p.deleteCar(KEY);
    p.setCarOnline('headunit', false); p.setCarOnline('headunit', true); p.advance(3000);
    out.forgotten = { session: p.snap.session, lastUsed: p.snap.receivers.rows.some((r) => r.isLastUsed) };
    // 删除此车机（= CastController.deleteCar）：它名下存的一起没了；正投着这一台时不删
    p = P('streaming');
    p.store.wifis = { ...(p.store.wifis ?? {}), 'easyconn.reverse|HU-0001': { name: 'Car-AP', password: 'car-pass-1234' } }; p.store.dpi = { 'easyconn.reverse|HU-0001': 160 }; p.setCarAutoConnect(false, 'easyconn.reverse|HU-0001');
    out.deleteWhileCasting = [p.deleteCar('easyconn.reverse|HU-0001'), !!p.store.wifis['easyconn.reverse|HU-0001'], p.snap.lastReceiver?.name ?? null];
    p.stopCasting(); p.advance(500);
    const had = ['wifis', 'dpi', 'formats', 'carAutoConnect'].map((k) => 'easyconn.reverse|HU-0001' in (p.store[k] ?? {}));
    // 删的是上次用的那一台、App 正自己接着替它再试：那一轮到此为止（= theUserTookOver(why: "deleted")）
    const retrying = P('retry-waiting'); retrying.store.lastReceiver = { ...CAR_MEMORY }; retrying.snap.lastReceiver = { ...CAR_MEMORY };
    out.deleteWhileRetrying = [!!retrying.snap.autoRetry, !!retrying.retryRound, retrying.deleteCar('easyconn.reverse|HU-0001'), retrying.snap.autoRetry, !!retrying.retryRound];
    // 正带着热点去连这一台（等的当中）：不给删，那一次接着办（= deleteCar 里暂定的那一台算在它名下）
    const joining = P('net-away'); joining.world.carNowhere = true; joining.act('join-cast', { id: 'easyconn.reverse|HU-0001' }, zh); joining.advance(5000);
    out.deleteWhileJoining = [joining.deleteCar('easyconn.reverse|HU-0001'), joining.ui.joining, joining.store.lastReceiver?.name ?? null, !!joining.store.wifis?.['easyconn.reverse|HU-0001']];
    out.deleted = [had, p.deleteCar('easyconn.reverse|HU-0001'), ['wifis', 'dpi', 'formats', 'carAutoConnect'].map((k) => 'easyconn.reverse|HU-0001' in (p.store[k] ?? {})), p.snap.lastReceiver, p.store.lastReceiver,
      p.snap.receivers.rows.some((r) => r.isLastUsed), p.snap.receivers.rows.some((r) => r.peer.identity === 'HU-0001')];
    // 帧率上限收紧协商出的帧率；车机重启热点换地址：重连时按身份跟到新地址；失败带对端、可重试
    p = P('streaming'); p.stopCasting(); p.updateSettings({ ...p.snap.settings, maxFrameRate: 30 }); p.cast(p.snap.receivers.rows.find((r) => r.peer.identity === 'HU-0001')); p.advance(2000);
    out.fpsCap = phase(p)?.format?.fps;
    // 比 30 低的存不下：读出来是 30
    p = P('list'); p.updateSettings({ ...p.snap.settings, maxFrameRate: 24 }); out.fpsFloor = [p.snap.settings.maxFrameRate, p.store.settings.maxFrameRate];
    p = P('streaming'); p.moveCar('headunit'); p.advance(500); p.interrupt(); p.advance(4000);
    out.followed = { kind: phase(p)?.kind, peer: p.snap.session?.peer.id };
    p = P('fail-unreachable'); out.failedPeer = { peer: p.snap.failedPeer?.id, retry: !!p.retryTarget()?.row };
    // 第一次打开：三页引导之后才碰本地网络；权限弹窗允许 / 不允许
    p = P('onboarding');
    out.onbStart = { page: p.ui.onboarding?.page, discovering: p.discovering, rows: p.snap.receivers.rows.length };
    p.act('onb-next', {}, zh); p.act('onb-next', {}, zh); out.onbLast = p.ui.onboarding?.page;
    p.act('onb-next', {}, zh); out.onbPrompt = p.ui.dialog?.kind;
    p.act('ln-allow', {}, zh); p.advance(800);
    out.onbAllowed = { onboarding: p.ui.onboarding, onboarded: p.store.onboarded, rows: p.snap.receivers.rows.length, issues: Object.keys(p.snap.receivers.issues).length };
    // 允许了本地网络之后紧接着是系统的蓝牙许可（App 头一次听蓝牙的那一下）；答了才收。蓝牙的许可早就答过的、选的投屏协议
    // 不是蓝牙帮得上的那一种的，不问
    out.onbBluetooth = [p.ui.dialog?.kind ?? null, p.world.bt];
    p.act('bt-allow', {}, zh); out.onbBluetooth.push(p.ui.dialog?.kind ?? null, p.world.bt);
    p = P('onboarding-permission'); p.act('onb-next', {}, zh); p.act('ln-deny', {}, zh); out.onbBluetooth.push(p.ui.dialog?.kind ?? null);
    p.act('bt-deny', {}, zh); out.onbBluetooth.push(p.ui.dialog?.kind ?? null, p.world.bt);
    p = P('onboarding-permission'); p.world.bt = 'allowed'; p.act('onb-next', {}, zh); p.act('ln-allow', {}, zh); out.onbBluetoothAnswered = p.ui.dialog?.kind ?? null;
    p = P('onboarding-permission'); p.store.settings.receiverProtocol = 'browser.receiver'; p.boot(); p.ui.onboarding = { page: 2 };
    p.act('onb-next', {}, zh); p.act('ln-allow', {}, zh); out.onbBluetoothOtherProtocol = [protocolOf(p), p.ui.dialog?.kind ?? null, p.world.bt];
    p = P('onboarding'); p.act('onb-skip', {}, zh); out.onbSkip = p.ui.onboarding?.page;
    p.act('onb-next', {}, zh); p.act('ln-deny', {}, zh); p.advance(800);
    out.onbDenied = Object.values(p.snap.receivers.issues).map((i) => i.kind);
    return out;
  })()`);
  writeFileSync(join(shots, 'semantic.json'), JSON.stringify(semantic, null, 2));

  const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  check(eq(semantic.first, { rows: 0, issues: [], sinks: ['easyconn.reverse'] }), '第一次打开：只找选定的投屏协议（默认 EasyConn），还没找到车机', JSON.stringify(semantic.first));
  check(eq(semantic.list, ['我的车']), '附近有车机：列表里只有 EasyConn 的那一台', JSON.stringify(semantic.list));
  check(eq(semantic.carlife, ['车机 192.168.43.80', '自动搜索车机（实验性）']) && eq(semantic.carlifeEn, ['Car 192.168.43.80', 'Search for Cars (Experimental)']), '换成 CL：只找 CL 的车机，按地址称呼、界面上不写协议名', JSON.stringify([semantic.carlife, semantic.carlifeEn]));
  check(eq(semantic.browserRows, ['browser.receiver']), '换成浏览器：只有车机浏览器那一行', JSON.stringify(semantic.browserRows));
  check(eq(semantic.lockedWhileCasting, { protocol: 'easyconn.reverse', phase: 'streaming' }), '投着的时候换协议不理会', JSON.stringify(semantic.lockedWhileCasting));
  check(eq(semantic.carlifeAuto, { phase: 'streaming', format: '1280x720', header: '自动搜索车机（实验性）', audio: 'off:receiverTakesNone' }), 'CL 自动搜索：连上在线的那台，不收声音', JSON.stringify(semantic.carlifeAuto));
  check(eq(semantic.carlifeAutoNone, { failure: ['link', 'receiverNotResponding'], title: '无法连接车机', retry: true }), 'CL 自动搜索没有车机回应：握手超时后失败，标题不点名，可以重试', JSON.stringify(semantic.carlifeAutoNone));
  check(eq(semantic.permission, { 'easyconn.reverse': { kind: 'localNetworkPermissionDenied' } }), '权限被拒记成选定协议的问题', JSON.stringify(semantic.permission));
  check(eq(semantic.auto, { phase: 'streaming', peer: '192.168.43.77:10930', lastUsed: '我的车' }), '上次的车出现：自动连上（车载界面不用等系统广播）', JSON.stringify(semantic.auto));
  check(semantic.connecting === 'connecting', '连接中', semantic.connecting);
  check(eq(semantic.starting, { kind: 'starting', width: 1904, fps: 30, source: 'carplay.same-device' }), '已协商、等第一帧；内容源是车载界面', JSON.stringify(semantic.starting));
  check(semantic.streaming.kind === 'streaming' && semantic.streaming.history >= 40 && semantic.streaming.fps > 20 && semantic.streaming.remembered === '我的车' && semantic.streaming.source === 'carplay.same-device', '投屏中：有历史、帧率正常、记住了车', JSON.stringify(semantic.streaming));
  check(semantic.reconnecting?.kind === 'reconnecting' && semantic.reconnecting.attempt === 2 && semantic.reconnecting.cause.stage === 'media' && semantic.reconnecting.cause.reason === 'receiverUnreachable', '重连第 2 次，原因是媒体阶段连不上', JSON.stringify(semantic.reconnecting));
  check(semantic.reconnected.kind === 'streaming' && semantic.reconnected.reconnects === 1 && semantic.reconnected.failure === null, '车机恢复后接上，重连计一次', JSON.stringify(semantic.reconnected));
  check(semantic.waiting === 'waitingForLink' && semantic.waitingRecovered.kind === 'streaming' && semantic.waitingRecovered.reconnects === 1, '热点断开等网络，恢复后接上', JSON.stringify([semantic.waiting, semantic.waitingRecovered]));
  // 出过画面之后重连用尽、只是连不上接收端了：归成「车机没再连回来」，不算失败
  check(semantic.giveup.session === null && semantic.giveup.failure === null && semantic.giveup.cause === 'receiverDidNotReturn', '出过画面之后重连用尽：车机没再连回来，不算失败', JSON.stringify(semantic.giveup));
  const expectFail = {
    'fail-unreachable': ['link', 'receiverUnreachable'], 'fail-timeout': ['link', 'receiverNotResponding'], 'fail-reject': ['handshake', 'rejectedByReceiver'],
    'fail-garbage': ['handshake', 'protocolViolation'], 'fail-format': ['negotiation', 'formatNotSupported'], 'fail-encoder': ['media', 'encoderUnavailable'],
    'fail-content': ['media', 'contentDidNotStart'], 'fail-notactivated': ['handshake', 'receiverNotActivated'],
    'fail-noreverse': ['handshake', 'receiverDidNotCallBack'], 'fail-portinuse': ['link', 'localPortInUse'],
  };
  for (const [k, [stage, reason]] of Object.entries(expectFail)) {
    const got = semantic[k];
    check(got && got[0] === stage && got[1] === reason && got[2] === true && got[3] === null, `${k} 归因 ${stage}/${reason}，没出过画面不记住`, JSON.stringify(got));
  }
  check(eq(semantic.noReverseCopy, ['与“我的车”的连接未完成', '请在车机上退出并重新打开投屏应用，然后重试。']) && semantic.portInUseCopy === '请关闭手机上的其他投屏应用，然后重试。',
    '答应了却不反连、端口被占：各自一种，建议说清下一步', JSON.stringify([semantic.noReverseCopy, semantic.portInUseCopy]));
  check(eq(semantic.audioSteps, ['playing', 'displaced', 'displaced', 'playing', 'playing', false, 'playing']), '车机切到别的音源：停在「车机在放别的」、车机不会把声音还回来；手机这一头又起了声音（在车载界面上点了播放）App 自己要回来，没有按钮；「投屏时传输声音」投着的时候拨了这一次不变（下次投屏生效）', JSON.stringify(semantic.audioSteps));
  check(semantic.audioReconnecting === 'idle' && eq(semantic.audioAfterReconnect, ['streaming', 'playing']), '重连期间声音是「暂无」，重连后照常出声', JSON.stringify([semantic.audioReconnecting, semantic.audioAfterReconnect]));
  check(semantic.audioNow === 'playing', '车载界面带声音', String(semantic.audioNow));
  check(eq(semantic.audioCarLife, ['streaming', 'off:receiverTakesNone']) && semantic.audioCarLifeRadio === 'off:receiverTakesNone', 'CL 不收声音：报「接收端不收」，也不会被「切走」', JSON.stringify([semantic.audioCarLife, semantic.audioCarLifeRadio]));
  check(eq(semantic.browser, { kind: 'streaming', sink: 'browser.receiver', width: 1920, viewers: null, source: 'carplay.same-device' }) && eq(semantic.browserNext, { viewers: 1, source: 'carplay.same-device' }), '车机浏览器在发送；观众数是待加字段', JSON.stringify([semantic.browser, semantic.browserNext]));
  check(eq(semantic.resLimit, [1280, 720]), '分辨率上限收紧浏览器画面（只缩不放）', JSON.stringify(semantic.resLimit));
  check(eq(semantic.resLargest, [1920, 1080]) && eq(semantic.resBoxes, [[3840, 2160], [3840, 1080], [7680, 4320]]),
    '分辨率上限最大的一档 3840 × 2160 也只是上限：没超出的不放大（浏览器还是 1920 × 1080），比它大的缩进去（超宽的按宽度缩），尺寸由车机定的不管', JSON.stringify([semantic.resLargest, semantic.resBoxes]));
  check(eq(semantic.manual, ['invalidHost', 'invalidHost', 'invalidHost', 'invalidPort', 'invalidPort', 'invalidPort', 'unknownProtocol', 'unknownProtocol']), '手动地址校验顺序与结果', JSON.stringify(semantic.manual));
  check(semantic.manualOK === null && semantic.manualPeer?.id === '[fe80::1]:10930' && semantic.manualPeer.identity === null, 'IPv6 加方括号、去首尾空白', JSON.stringify(semantic.manualPeer));
  check(semantic.manualRemembered === null, '手填地址不记成上次的车', JSON.stringify(semantic.manualRemembered));
  check(semantic.afterStop === null && semantic.afterFlap === null, '用户点了停止就算数：不被连回去，车机下线又出现（闪一下）也不自动连', JSON.stringify([semantic.afterStop, semantic.afterFlap]));
  check(eq(semantic.stopWhileJoining, [null, null, 1]) && eq(semantic.stopWhileRetrying, [null, 1]),
    '等的当中点了「停止投屏」（头一次点开始时、说了「未找到车机」后重试时）：车机随后出现不自己投', JSON.stringify([semantic.stopWhileJoining, semantic.stopWhileRetrying]));
  check(eq(semantic.stopThenGone, [null, null, 'streaming', 'streaming']),
    '投着时点了停止：车机下线不到 10 分钟又出现不连（60 秒、598 秒），满了的那一下才连（601 秒、700 秒）', JSON.stringify(semantic.stopThenGone));
  check(eq(semantic.stoppedAndListed, [null, 'streaming']) && eq(semantic.stoppedThenBack, [null, 'streaming', null, null, 'streaming']),
    '点了停止之后：留在前台，它一直在表里满 10 分钟，要到重新开始找才连；切出去一会儿再回来照常连、那一格放开（在车机上退出投屏的同一条）', JSON.stringify([semantic.stoppedAndListed, semantic.stoppedThenBack]));
  check(eq(semantic.carStopThenGone, [null, null, 'streaming']),
    '在车机上退出投屏和点停止同一条：它下线又出现，十分钟之内不连（60 秒、598 秒），满了的那一下连（601 秒）', JSON.stringify(semantic.carStopThenGone));
  check(eq(semantic.stopThenRelaunch, [[false, 'streaming'], [false, 'streaming']]) && eq(semantic.heldLetGo, [1, false, 0, 0]),
    '人工断开那一格、按着的那几台都只在内存里：App 重开照常连（没满十分钟的也连）；按着的回到前台就放开，重开是空的', JSON.stringify([semantic.stopThenRelaunch, semantic.heldLetGo]));
  check(eq(semantic.switchedOn, [null, 'streaming', null, 'streaming']),
    '「自动连接」从关拨到开：它在表里、没在投，当场连；人工断开之后的十分钟里拨开不连，满了的那一下连', JSON.stringify(semantic.switchedOn));
  check(eq(semantic.anyUsedCar, ['streaming', 'HU-0003', null, 'HU-0004', null]),
    '自动连的对象是任何一台用过的、「自动连接」开着的车机（不只是上次用的那一台）；没用过的、开关关着的不连', JSON.stringify(semantic.anyUsedCar));
  check(semantic.castAgainThenFlap === 'streaming' && semantic.notFoundThenAppears === 'streaming' && semantic.stopThenStartNotFound === 'streaming',
    '放开的：用户自己再点投（之后不是用户停的收场，下线再上线照旧连）；没找到车机之后车机出现自己连上（先前点过停止、又点了开始的也一样）',
    JSON.stringify([semantic.castAgainThenFlap, semantic.notFoundThenAppears, semantic.stopThenStartNotFound]));
  check(eq(semantic.gaveUp, [null, 'receiverDidNotReturn', 'streaming']) && eq(semantic.protocolBack, [null, true]),
    '车机没再连回来收的场、它还在表里：重新开始找时上膛；换投屏协议再换回来，上次用的那一台在表里也不自己投', JSON.stringify([semantic.gaveUp, semantic.protocolBack]));
  check(semantic.endedByItself === null && semantic.endedThenBack === 'streaming' && semantic.autoOff === null && eq(semantic.autoOffKept, [{ 'easyconn.reverse|HU-0001': false }, { 'easyconn.reverse|HU-0001': false }, '我的车'])
    && eq(semantic.autoOnAgain, {}) && semantic.autoOnFlap === 'streaming' && eq(semantic.forgotten, { session: null, lastUsed: false }),
    '不是用户停的收场：它一直在表里、留在前台重新找不连，切出去再回来照常连，下线再上线照旧连。这台车机的「自动连接」关着不连、别的都不动，只记关着的，拨回开再出现又连；删掉这台车机之后它再出现也不连、不算上次用的',
    JSON.stringify([semantic.endedByItself, semantic.endedThenBack, semantic.autoOff, semantic.autoOffKept, semantic.autoOnAgain, semantic.autoOnFlap, semantic.forgotten]));
  check(eq(semantic.deleteWhileCasting, [false, true, '我的车']) && eq(semantic.deleted, [[true, true, true, true], true, [false, false, false, false], null, null, false, true]),
    '删除此车机：正投着这一台时不删、什么都不动；停了之后删得掉——车机热点、屏幕 DPI、记着的像素、自动连接的开关、「上次用的是它」一起没了，它还在网络上就照没用过的车机列着',
    JSON.stringify([semantic.deleteWhileCasting, semantic.deleted]));
  check(eq(semantic.deleteWhileRetrying, [true, true, true, null, false]), '删除此车机：App 正自己接着替它再试的那一轮一并停下', JSON.stringify(semantic.deleteWhileRetrying));
  check(eq(semantic.deleteWhileJoining, [false, 'easyconn.reverse|HU-0001', '我的车', true]), '删除此车机：正带着热点去连这一台时不给删，那一次接着办、存着的都在', JSON.stringify(semantic.deleteWhileJoining));
  check(semantic.fpsCap === 30, '帧率上限收紧协商帧率', String(semantic.fpsCap));
  check(eq(semantic.fpsFloor, [30, 30]), '帧率上限存不下比 30 低的：读出来是 30', JSON.stringify(semantic.fpsFloor));
  check(eq(semantic.followed, { kind: 'streaming', peer: '192.168.43.91:10930' }), '重连跟着车机换到新地址', JSON.stringify(semantic.followed));
  check(eq(semantic.failedPeer, { peer: '192.168.43.77:10930', retry: true }), '失败带对端、可重试', JSON.stringify(semantic.failedPeer));
  check(eq(semantic.onbStart, { page: 0, discovering: false, rows: 0 }) && semantic.onbLast === 2 && semantic.onbPrompt === 'lnPrompt', '第一次打开：引导三页后才出 iOS 的权限弹窗，之前不碰本地网络', JSON.stringify([semantic.onbStart, semantic.onbLast, semantic.onbPrompt]));
  check(eq(semantic.onbAllowed, { onboarding: null, onboarded: true, rows: 1, issues: 0 }) && semantic.onbSkip === 2 && eq(semantic.onbDenied, ['localNetworkPermissionDenied']), '允许后开始找车机；跳过直接到权限说明；不允许时首页说没有权限', JSON.stringify([semantic.onbAllowed, semantic.onbSkip, semantic.onbDenied]));
  check(eq(semantic.onbBluetooth, ['btPrompt', 'unknown', null, 'allowed', 'btPrompt', null, 'denied']) && semantic.onbBluetoothAnswered === null
    && eq(semantic.onbBluetoothOtherProtocol, ['browser.receiver', null, 'unknown']),
    '第一次打开：本地网络的许可答了（许不许都一样）紧接着问蓝牙的；蓝牙早答过的、选的是车机浏览器的不问', JSON.stringify([semantic.onbBluetooth, semantic.onbBluetoothAnswered, semantic.onbBluetoothOtherProtocol]));

  // ---------- 2. 帮手 ----------
  // 页面是在下一帧重画的（scheduleLive → requestAnimationFrame）。点了之后先等这一帧画完，再往下读、往下点：
  // 机器挤的时候一帧可以晚到几百毫秒，只固定等一会儿不够——读到的是还没重画的页面，要点的东西也可能还不在。
  // 一秒还没等到这一帧就不等了（页面不出帧的时候不能把整套卡死），照旧往下走
  const painted = () => page.eval(`new Promise((done) => { const giveUp = setTimeout(() => done(false), 1000);
    requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(giveUp); done(true); })); })`);
  const click = async (selector, what) => {
    const ok = await page.eval(`(() => { const el = document.querySelector(${JSON.stringify(selector)}); if (!el) return false; el.click(); return true; })()`);
    check(ok, `点得到：${what}`, selector);
    await painted();
    await sleep(120);
  };
  const text = () => page.eval(`document.querySelector('#ios').innerText`);

  // ---------- 3. 加载场景、量第一屏 ----------
  const shot = async (name) => { await sleep(250); await page.screenshot(join(shots, `${name}.png`)); };
  const setPrefs = (h) => page.eval(`(() => { location.hash = ${JSON.stringify(h)}; location.reload(); })()`);
  const load = async (hash) => {
    await setPrefs(hash);
    await sleep(400);
    await page.waitFor(`document.querySelector('#ios-main .content') !== null`, { what: '重新加载' });
    await sleep(500);
  };
  // 不用滚就点得到：按钮露在标签栏上面的部分至少有一个 44pt 的点按区域（按钮比 44 矮就要整个露出来）。
  const inFirstScreen = (selector) => page.eval(`(() => {
    const el = document.querySelector('#ios ' + ${JSON.stringify(selector)});
    if (!el) return 'missing';
    const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const r = el.getBoundingClientRect(), screen = document.querySelector('#ios').getBoundingClientRect();
    const tabbar = document.querySelector('#ios .tabbar');
    const bottom = el.closest('.onb') || !tabbar ? screen.bottom : tabbar.getBoundingClientRect().top;
    const visible = Math.min(r.bottom, bottom) - Math.max(r.top, screen.top);
    return visible >= Math.min(44 * s, r.height) - 0.5 || 'visible ' + Math.round(visible / s) + 'pt';
  })()`);
  // ---------- 4. 截图 ----------
  await load('preset=home-casting'); await shot('live-home-casting-zh-light');
  await load('preset=list&theme=dark&lang=en'); await shot('live-list-en-dark');
  await load('preset=streaming&speed=1'); await shot('live-details-streaming');
  await load('preset=reconnecting&api=next'); await shot('live-reconnecting-next');
  await load('preset=browser&api=next&theme=dark'); await shot('live-browser-next-dark');
  await load('preset=fail-unreachable&lang=en'); await shot('live-failure-en');
  await load('preset=settings&dt=1.35'); await shot('live-settings-xl');
  await load('preset=onboarding'); await shot('live-onboarding');
  await load('preset=onboarding-prompt&theme=dark&lang=en'); await shot('live-onboarding-prompt-en-dark');
  await load('preset=home-failure&orient=landscape'); await shot('live-landscape-home-failure');
  await load('preset=onboarding&orient=landscape&theme=dark'); await shot('live-landscape-onboarding-dark');
  await load('preset=cars-two-casting&orient=landscape&lang=en'); await shot('live-landscape-cars-en');
  await load('preset=audio-displaced&api=next'); await shot('live-audio-displaced-next');
  // 声音被车机切走时的详情（= CastPresentation.castDetail）：顶上那一行「正在投屏 · 车机正在播放其他音源」，下面一句说现状，
  // 只有「停止投屏」；不另起一组、没有「恢复投屏声音」按钮——手机这一头又起了声音，App 自己把声音要回来
  const displacedDetail = async () => JSON.parse(await page.eval(`JSON.stringify((() => {
    const head = document.querySelector('#ios .content .detail-head');
    return { status: head?.querySelector('.t')?.innerText.trim() ?? null, how: head?.querySelector('.s')?.innerText.trim() ?? null,
      buttons: [...(head?.closest('section')?.querySelectorAll('button') ?? [])].map((b) => b.innerText.trim()),
      resume: document.querySelectorAll('#ios [data-act="resume-audio"], #ios .audio-group').length,
      mentions: /恢复投屏声音|Resume Casting Audio/.test(document.querySelector('#ios .content')?.innerText ?? '') };
  })())`));
  const displacedZh = await displacedDetail();
  await load('preset=audio-displaced&api=next&lang=en');
  const displacedEn = await displacedDetail();
  check(eq(displacedZh, { status: '正在投屏 · 车机正在播放其他音源', how: '车机已切换至收音机或本地音乐，投屏声音已暂停。', buttons: ['停止投屏'], resume: 0, mentions: false })
    && eq(displacedEn, { status: 'Casting · Car is playing another source', how: 'The car switched to the radio or its own music, so casting audio is paused.', buttons: ['Stop Casting'], resume: 0, mentions: false }),
    '声音被车机切走时的详情：状态「正在投屏 · 车机正在播放其他音源」、下面一句现状、只有「停止投屏」；没有「恢复投屏声音」按钮，也不另起一组', JSON.stringify([displacedZh, displacedEn]));
  // 那一句只在画面照常投着时说：车机这时又切到了别的界面，说明照旧是「再打开投屏应用」那一句，和声音没被切走时一样
  await load('preset=audio-displaced&api=next');
  await page.eval(`(() => { live.setCarAway(true); return 1; })()`);
  await sleep(300);
  const awayDisplaced = await displacedDetail();
  await page.eval(`(() => { live.phonePlaysAgain(); return 1; })()`);
  await sleep(300);
  const awayPlaying = await displacedDetail();
  check(!!awayDisplaced.how && awayDisplaced.how !== displacedZh.how && awayDisplaced.how === awayPlaying.how && awayDisplaced.resume === 0,
    '声音被车机切走、车机又切到了别的界面：详情的说明留给「车机切到别的界面」那一句，不被声音那一句盖掉', JSON.stringify([awayDisplaced, awayPlaying]));
  const fullShot = async (name) => {
    const { width, height } = await page.eval(`({ width: document.documentElement.scrollWidth, height: document.documentElement.scrollHeight })`);
    const r = await page.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true, clip: { x: 0, y: 0, width, height, scale: 0.75 } });
    writeFileSync(join(shots, `${name}.png`), Buffer.from(r.data, 'base64'));
  };
  await load('mode=overview'); await sleep(600); await fullShot('overview-zh-light');
  await load('mode=overview&theme=dark&lang=en&api=next'); await sleep(600); await fullShot('overview-en-dark-next');

  // ---------- 5. 文案规范里能机检的条款、第三方名称、点按区域、主要流程 ----------
  await load('preset=list');
  const lint = await page.eval(`(() => {
    // 系统自己的弹窗（iOS 的字）和原型自己的提示不算 App 文案
    const skip = new Set(['permissionPrompt', 'btPrompt', 'toastGranted', 'diagnosticsShared']);
    const out = { zh: [], en: [] };
    const walk = (lang, v, path) => {
      if (typeof v === 'string') out[lang].push([path, v]);
      else if (typeof v === 'function') { try { const r = v(2, '我的车'); if (typeof r === 'string') out[lang].push([path, r]); } catch (e) {} }
      else if (Array.isArray(v)) v.forEach((x, i) => walk(lang, x, path + '[' + i + ']'));
      else if (v && typeof v === 'object') for (const [k, x] of Object.entries(v)) if (!skip.has(k)) walk(lang, x, path ? path + '.' + k : k);
    };
    walk('zh', COPY2.zh, ''); walk('en', COPY2.en, '');
    const chars = (t) => t.replace('/ \\\\ @ ? #', '');
    const banned = {
      zh: [/你/, /[吧呢啦哦吗]/, /[？?！!]/, /看看|试试|一下|出了点/, /接收端|握手|(?<!输)出画面|拷贝|忘掉/,
        // 口语：和 CastCopyTests.colloquialChinese 是同一份，一条一类，改一边要改另一边
        /没/, /[这那]/, /它|把/, /(?<![轻热])点/, /里/, /着/, /(?<![需必重主摘])要(?!求)/, /就(?!绪)/, /(?<![必选])填(?!写)/,
        /连[上回不法]|来连|去连/, /带了|关开|关掉|划掉|换[了过]|等了|投过/, /可以试|多半|不了|一字不差|别的|跟不上|发虚/,
        /怎么|哪一|多久|能看到|能填/, /幅/, /已发(?![送现])/, /时应用/],
      en: [/\\b(we|we’ll|us|our)\\b/i, /[!?]/, /\\bjust\\b/i, /—/, /Something went wrong/],
    };
    const hits = [];
    for (const lang of ['zh', 'en']) for (const [path, text] of out[lang]) for (const re of banned[lang]) if (re.test(chars(text))) hits.push(lang + ' ' + path + '：' + text);
    return { count: out.zh.length + out.en.length, hits };
  })()`);
  check(lint.count > 300 && lint.hits.length === 0, `文案没有口语、问句、感叹和内部用语（中英共 ${lint.count} 条）`, `${lint.hits.length} 条：\n` + lint.hits.slice(0, process.env.CASTLINK_LINT_ALL ? 999 : 8).join('\n'));

  // 界面上不出现第三方的产品名、协议名、品牌名与车型名。名单与 CastCopyTests、
  // Tools/ci/ui-names.py 共用；中文按子串，含拉丁字母的按整词、不分大小写；代码标识符形状的（全小写、点分）不算。
  // 环境变量 CASTLINK_UI_NAMES_EXTRA 给了另一份名单的路径（不在仓库里的）就连它一起查；给了却读不了，当场抛错。
  const listedNames = (path) => readFileSync(path, 'utf8').split('\n').map((s) => s.trim()).filter((s) => s && !s.startsWith('#'));
  const uiNames = listedNames(join(root, 'Tools/ci/ui-names.txt'));
  const publicNameCount = uiNames.length;
  if (process.env.CASTLINK_UI_NAMES_EXTRA) for (const name of listedNames(process.env.CASTLINK_UI_NAMES_EXTRA)) if (!uiNames.includes(name)) uiNames.push(name);
  const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const nameRes = uiNames.map((n) => [n, /[A-Za-z]/.test(n) ? new RegExp(`(?<![A-Za-z])${escapeRe(n)}(?![A-Za-z])`, 'i') : new RegExp(escapeRe(n))]);
  const namesIn = (t) => nameRes.filter(([, re]) => re.test(t)).map(([n]) => n);
  // 设置的「投屏协议」一栏用 EasyConn 作第一种协议的名字，所以它不在名单里；名单上其余的照旧拦
  const stillCaught = ['亿连车机', 'CarLife 车机', 'carplay', '百度地图', 'Baidu Maps'].filter((t) => namesIn(t).length === 0);
  check(namesIn('EasyConn：车机上的投屏应用（默认）。').length === 0 && stillCaught.length === 0, '协议名 EasyConn 不算第三方名称；名单上其余的名字照旧拦得住', `没拦住：${stillCaught.join('、')}；EasyConn 被拦：${namesIn('EasyConn').join('、')}`);
  // 仿真面板里接口快照的 JSON 是内部数据（和诊断导出一样，含内核写死的 CarLife 条目名），不算界面；
  // 其余可见文字里，引号里的全小写标识与点分标识（easyconn.reverse、carplay.loopback）是代码标识符
  const withoutIdentifiers = (t) => t.replace(/"[a-z0-9._:\-]+"/g, '""').replace(/(?<![A-Za-z0-9])[a-z0-9_]+(?:[.:][a-z0-9_]+)+/g, '');
  const copyTexts = await page.eval(`(() => {
    const skip = new Set(['permissionPrompt', 'btPrompt', 'toastGranted', 'diagnosticsShared']);
    const out = [];
    const walk = (lang, v, path) => {
      if (typeof v === 'string') out.push([lang, path, v]);
      else if (typeof v === 'function') { try { const r = v(2, '我的车'); if (typeof r === 'string') out.push([lang, path, r]); } catch (e) {} }
      else if (Array.isArray(v)) v.forEach((x, i) => walk(lang, x, path + '[' + i + ']'));
      else if (v && typeof v === 'object') for (const [k, x] of Object.entries(v)) if (!skip.has(k)) walk(lang, x, path ? path + '.' + k : k);
    };
    walk('zh', COPY2.zh, ''); walk('en', COPY2.en, '');
    return out;
  })()`);
  const copyNameHits = copyTexts.filter(([, , t]) => !/^[a-z0-9._:\-]+$/.test(t) && namesIn(t).length).map(([l, path, t]) => `${l} ${path}：${t}`);
  check(publicNameCount > 5 && copyTexts.length > 300 && copyNameHits.length === 0, `文案里没有第三方名称（中英共 ${copyTexts.length} 条，名单 ${uiNames.length} 个）`, copyNameHits.slice(0, 8).join('\n'));
  const presetIds = await page.eval(`[...new Set([...document.querySelectorAll('[data-preset]')].map((b) => b.dataset.preset))]`);
  const visibleNameHits = [];
  for (const id of presetIds) for (const combo of ['lang=zh', 'lang=en']) {
    await load(`preset=${id}&api=next&${combo}`);
    const found = namesIn(withoutIdentifiers(await page.eval(`document.body.innerText.replace(document.getElementById('json')?.innerText ?? '', '')`)));
    if (found.length) visibleNameHits.push(`${id}（${combo}）：${found.join('、')}`);
  }
  check(presetIds.length > 25 && visibleNameHits.length === 0, `原型页的可见文字里没有第三方名称（${presetIds.length} 个场景 × 中英，含仿真面板，不含接口快照的 JSON）`, visibleNameHits.slice(0, 8).join('\n'));
  // 待定的用词只写在 TERMS 里，文案一律引用：改主意时改一处（Swift 那边由 CastCopyTests 卡着）
  const protoSource = readFileSync(join(root, 'mockups/index.html'), 'utf8');
  const v2Block = protoSource.slice(protoSource.indexOf('const COPY_V2 = {'), protoSource.indexOf('\nconst mergeCopy'));
  const directTerms = v2Block.match(/屏幕共享|忽略此车机|轻点|Screen Sharing|[Ss]creen sharing|Forget This Car/g) ?? [];
  check(protoSource.includes('const TERMS = {') && v2Block.length > 1000 && directTerms.length === 0,
    '待定用词只写在 TERMS 里，文案里不直接写', directTerms.join('、'));
  // 文案表里同一个对象不把一个键写两遍：后一个会悄悄盖掉前一个，页面照样画得出来，只是写上去的不是想写的那一句
  // （连接过程的「进行中」和记录列表的「正在投屏」写成过同一个键）。登记的两处是留下来的旧写法：在用的是后一个，
  // 前一个读不到。登记的哪一处不再重复了，这一项也不过，免得名单过期
  const knownDuplicateKeys = ['COPY_V2.en.viaInterface', 'COPY_V2.zh.viaInterface'];
  let duplicateKeys;
  try {
    duplicateKeys = ['COPY', 'TERMS', 'COPY_V2'].flatMap((table) => duplicateKeysIn(protoSource, `const ${table} = `).map((path) => `${table}.${path}`)).sort();
  } catch (error) {
    duplicateKeys = [`文案表扫不下去：${error.message}`];
  }
  check(eq(duplicateKeys, knownDuplicateKeys), `文案表里同一个对象没有写了两遍的键（登记的 ${knownDuplicateKeys.length} 处旧写法除外）`, duplicateKeys.join('、'));
  // 点按区域、溢出、末行字数：每一幕竖放横放都量（开关、分段控件、标签栏和导航栏是系统控件，点按区域 iOS 自己管）
  const bPresets = ['first', 'list', 'home-casting', 'home-failure', 'cars-two-casting', 'cl-home', 'connecting', 'streaming', 'fail-unreachable', 'browser', 'onboarding',
    'settings', 'recent-casts', 'cast-detail', 'manual-error', 'audio-displaced&api=next', 'settings-audio-off&api=next', 'preview-home', 'diagnostics', 'fail-cert-expired'];
  const bSmall = [], bOverflow = [], bWidows = [];
  for (const orient of ['portrait', 'landscape']) for (const preset of bPresets) {
    await load(`preset=${preset}&orient=${orient}`);
    const r = await page.eval(`(() => {
      const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
      const small = [...document.querySelectorAll('#ios .content button, #ios .layer button')]
        .filter((b) => b.offsetParent !== null && !b.closest('.segc') && !b.classList.contains('switch') && b.dataset.act !== 'picker-cancel')
        .map((b) => { const r = b.getBoundingClientRect(); return b.dataset.act + ' ' + Math.round(r.width / s) + '×' + Math.round(r.height / s); })
        .filter((x) => { const [w, h] = x.split(' ')[1].split('×').map(Number); return w < 44 || h < 44; });
      const c = document.querySelector('#ios-main .content');
      // 末行不少于三个字：只看含汉字、折成两行以上的文字块
      const widows = [];
      for (const el of document.querySelectorAll('#ios .b-title, #ios .b-sub, #ios .hero .name, #ios .hero .detail, #ios .onb h1, #ios .onb p, #ios .gf, #ios .row .t, #ios .row .s, #ios .b-help')) {
        if (el.offsetParent === null || !/[\u4e00-\u9fff]/.test(el.innerText)) continue;
        const tops = [], range = document.createRange(), walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        for (let n = walker.nextNode(); n; n = walker.nextNode()) for (let i = 0; i < n.length; i++) {
          if (/\s/.test(n.data[i])) continue;
          range.setStart(n, i); range.setEnd(n, i + 1);
          const rect = range.getBoundingClientRect();
          if (rect.width || rect.height) tops.push(rect.top + rect.height / 2);
        }
        if (tops.length < 2) continue;
        const lineHeight = parseFloat(getComputedStyle(el).fontSize) * s;
        const last = Math.max(...tops), first = Math.min(...tops);
        if (last - first < lineHeight / 2) continue;
        const onLast = tops.filter((t) => last - t < lineHeight / 2).length;
        if (onLast < 3) widows.push(el.innerText.trim().slice(-8));
      }
      return { small, overflow: c.scrollWidth > c.clientWidth + 1, card: !!document.querySelector('#ios .b-card'), widows };
    })()`);
    for (const x of r.small) bSmall.push(`${preset}/${orient}: ${x}`);
    if (r.overflow) bOverflow.push(`${preset}/${orient}`);
    for (const w of r.widows) bWidows.push(`${preset}/${orient}：…${w}`);
  }
  check(bSmall.length === 0 && bOverflow.length === 0, '能点的都至少 44×44，横竖都不横向溢出', [...bSmall, ...bOverflow].join('；'));
  check(bWidows.length === 0, '中文的标题与说明折行时末行不少于三个字', bWidows.join('；'));
  // 首页每台车那一行的副标题是单行、放不下就截尾（= CastStatusLabel：平常字号 lineLimit(1)）。上面那一圈只看得到各幕
  // 正好演到的句子，这里把它可能出现的中文句子逐句量：竖放时都要放得下。
  // - 句子从文案表里按组取（一组里以后加了句子自动进来）：状态、失败原因、被按住不自动连的、蓝牙那一组的各步；
  //   带数字的按最宽的算（第 8 次重连、30 / 30 秒、3840 × 2160）；拼出来的那两种（带尺寸、声音被车机切走）照首页自己的
  //   拼法拼（homeRowsB）。
  // - 框宽取竖放时几幕里量到的最窄的那一格；句子的宽和框宽都按没缩放的版面量（offsetWidth / clientWidth）。
  // - 管不到的：横放（正投着时左半栏更窄）、英文、比原型窄的手机；文案表里新开一组、
  //   又没有加进下面这张单子的句子。
  const subtitleFrames = [];
  for (const preset of ['list', 'home-casting', 'home-failure', 'cars-two-casting']) {
    await load(`preset=${preset}&orient=portrait&speed=0`);
    subtitleFrames.push(...await page.eval(`[...document.querySelectorAll('#ios .content .home-row .rt .s')].filter((e) => e.offsetParent !== null && getComputedStyle(e).whiteSpace === 'nowrap').map((e) => e.clientWidth)`));
  }
  const subtitleFit = await page.eval(`((frame) => {
    const zh = copyOf('zh');
    const anchor = document.querySelector('#ios .content .home-row .rt .s');
    if (!anchor) return null;
    const probe = document.createElement('span'), cs = getComputedStyle(anchor);
    probe.style.cssText = 'position:absolute;visibility:hidden;white-space:nowrap;font:' + cs.font + ';letter-spacing:' + cs.letterSpacing;
    anchor.parentElement.appendChild(probe);
    const sentences = [];
    const add = (text) => { if (typeof text === 'string' && text && !sentences.includes(text)) sentences.push(text); };
    const strip = (text) => text.replace(/[。.]+$/, '');
    // 投着、连着时的状态
    for (const v of Object.values(zh.st)) add(v);
    add(zh.st.reconnecting(8)); add(zh.st.viewers(99)); add(zh.carAway.title);
    add(zh.b.ble.joiningCount(30, 30)); add(zh.b.wifi.browser.joining);
    const card = (preset, change) => { const p = new Proto({}); p.applyPreset(preset); change?.(p.snap.session); return homeRowsB(p, zh, 'zh').rows[0]?.short; };
    add(card('home-casting'));
    add(card('home-casting', (session) => { session.phase.format.width = 3840; session.phase.format.height = 2160; }));
    add(card('audio-displaced'));
    add(card('audio-displaced', (session) => { session.phase.format.width = 3840; session.phase.format.height = 2160; }));
    // 失败的那一句（去掉句号）
    for (const v of Object.values(zh.reason)) if (Array.isArray(v)) add(strip(v[0]));
    for (const v of [zh.b.ble.didNotJoin, zh.b.ble.carAppNotFound, zh.b.wifi.browser.failed, zh.b.wifi.browser.mismatch]) add(strip(v));
    add(zh.b.awaitTimedOut);
    // 没在投的那一句
    for (const v of [zh.lastUsed, zh.probedSubtitle, zh.lastUsed + ' · ' + zh.probedSubtitle, zh.carLifeAutoSub, zh.b.notCasting,
      zh.b.notCasting + ' · 192.168.100.100', zh.b.awaiting, zh.b.receiverAskedToStop, zh.b.wifiNeeded, zh.b.wifi.browser.needed,
      zh.b.wifi.browser.held, zh.b.net.onCarHotspot, zh.b.net.notOn, zh.b.net.onButNoCar, zh.b.net.joining]) add(v);
    for (const v of Object.values(zh.b.held)) add(v);
    // 蓝牙那一组
    for (const v of [zh.b.ble.heard, zh.b.ble.pairingFailed, zh.b.ble.failed]) add(v);
    for (const v of Object.values(zh.b.ble.steps)) add(v);
    const over = [];
    let widest = 0;
    for (const text of sentences) {
      probe.textContent = text;
      const width = probe.offsetWidth;
      widest = Math.max(widest, width);
      if (width > frame) over.push(text + '（宽 ' + width + '，超 ' + (width - frame) + '）');
    }
    probe.remove();
    return { count: sentences.length, widest, over };
  })(${Math.min(...subtitleFrames)})`);
  check(subtitleFrames.length >= 4 && Math.min(...subtitleFrames) > 200 && !!subtitleFit && subtitleFit.count > 60 && subtitleFit.widest > 150 && subtitleFit.over.length === 0,
    `中文下首页那一行的副标题逐句放得下（竖放：${subtitleFit?.count} 句，最宽的 ${subtitleFit?.widest}，那一格 ${Math.min(...subtitleFrames)}）`, subtitleFit ? subtitleFit.over.join('；') : '没量成');
  // 同一条再看两样：每行右边的值（`.trail`），和失败、等待、设置里那几种带长句子的详情。改用词时「+1.7 秒 · 未发送 Wi‑Fi 信息」（换成「热点」时又写成过「未发送热点信息」）
  // 在「连接过程」那一行折出过一个字，上面那一圈看不到它（不看值那一列，也不进这几种详情）
  const widowPresets = ['cast-detail', 'recent-casts', 'diagnostics', 'diagnostics-failed', 'fail-cert-expired', 'fail-cert-reimport', 'fail-cert-built-in', 'fail-wifi-name', 'fail-wifi-password', 'fail-wifi-rejoin', 'fail-wifi-rejoined', 'fail-hotspot', 'fail-phone', 'fail-notactivated-gone', 'fail-wifi-gone',
    'searching-long', 'starting-long', 'phone-recall', 'wifi-rejoin', 'stats-behind', 'dpi-car-picker', 'wifi-per-car'];
  const moreWidows = [];
  for (const orient of ['portrait', 'landscape']) for (const preset of widowPresets) {
    await load(`preset=${preset}&orient=${orient}`);
    const found = await page.eval(`(() => {
      const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
      const widows = [];
      for (const el of document.querySelectorAll('#ios .trail, #ios .b-title, #ios .b-sub, #ios .hero .name, #ios .hero .detail, #ios .gf, #ios .row .t, #ios .row .s, #ios .b-help')) {
        if (el.offsetParent === null || !/[\u4e00-\u9fff]/.test(el.innerText)) continue;
        const tops = [], range = document.createRange(), walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        for (let n = walker.nextNode(); n; n = walker.nextNode()) for (let i = 0; i < n.length; i++) {
          if (/\s/.test(n.data[i])) continue;
          range.setStart(n, i); range.setEnd(n, i + 1);
          const rect = range.getBoundingClientRect();
          if (rect.width || rect.height) tops.push(rect.top + rect.height / 2);
        }
        if (tops.length < 2) continue;
        const lineHeight = parseFloat(getComputedStyle(el).fontSize) * s;
        const last = Math.max(...tops), first = Math.min(...tops);
        if (last - first < lineHeight / 2) continue;
        if (tops.filter((t) => last - t < lineHeight / 2).length < 3) widows.push(el.innerText.trim().slice(-10));
      }
      return widows;
    })()`);
    for (const w of found) moreWidows.push(`${preset}/${orient}：…${w}`);
  }
  check(moreWidows.length === 0, '每行右边的值、失败和等待那几种详情：折行时末行也不少于三个字', moreWidows.join('；'));
  // 首页那一行名字下面那一句只有一行、放不下截断：失败的那一句（原因，不带句号）每一种都要放得下，不然被截掉的正是后半句
  // 「…不一致」「…占用」。原来有三种放不下（名称不一致、端口占用、个人热点），写短了
  await load('preset=list');
  const reasonFit = await page.eval(`(() => {
    const ref = [...document.querySelectorAll('#ios .home-row *')].find((e) => e.children.length === 0 && getComputedStyle(e).textOverflow === 'ellipsis' && e.clientWidth > 200);
    if (!ref) return null;
    const box = ref.clientWidth, keep = ref.textContent, range = document.createRange(), tooLong = [], idleTooLong = [];
    const widthOf = (text) => { ref.textContent = text; range.selectNodeContents(ref); return Math.round(range.getBoundingClientRect().width); };
    const reasons = Object.entries(copyOf('zh').reason);
    for (const [name, pair] of reasons) {
      const text = pair[0].replace(/[。.]+$/, '');
      const width = widthOf(text);
      if (width > box) tooLong.push(name + ' ' + width + ' > ' + box + '：' + text);
    }
    // 没在投时那一句里长的几种：被按住的两种、要先填 Wi‑Fi 的
    const b = copyOf('zh').b;
    const idle = [...Object.entries(b.held).map(([name, text]) => ['held.' + name, text]), ['wifiNeeded', b.wifiNeeded]];
    for (const [name, text] of idle) {
      const width = widthOf(text);
      if (width > box) idleTooLong.push(name + ' ' + width + ' > ' + box + '：' + text);
    }
    ref.textContent = keep;
    return { count: reasons.length, tooLong, idleCount: idle.length, idleTooLong };
  })()`);
  check(!!reasonFit && reasonFit.count > 15 && reasonFit.tooLong.length === 0, `首页那一行：每一种失败原因一行放得下（${reasonFit?.count} 种）`, reasonFit ? reasonFit.tooLong.join('；') : '没找到那一句');
  check(!!reasonFit && reasonFit.idleCount === 3 && reasonFit.idleTooLong.length === 0, '首页那一行：被按住的两句、「尚未设置车机热点」一行放得下', reasonFit ? reasonFit.idleTooLong.join('；') : '没找到那一句');
  for (const [preset, selector, what] of [
    ['list', '.content [data-act="cast-pick"][data-id*="192.168.43.77"]', '首页“我的车”下面的「开始投屏」'],
    ['home-casting', '.content .home-action[data-act="stop"]', '首页那台车下面的「停止投屏」'],
    ['streaming', '.content [data-act="stop"]', '详情里的「停止投屏」'],
    ['home-failure', '.content .home-action[data-act="retry"]', '首页那台车下面的「重试」'],
  ]) {
    await load(`preset=${preset}&orient=landscape`);
    const seen = await inFirstScreen(selector);
    check(seen === true, `横放时不用滚就点得到${what}`, String(seen));
  }
  // 横放的首页（= HomeView 的横排）。没在投：列表限宽、居中，
  // 不拉成一长条。正在投、有预览：左边列表、右边预览单独一栏。卡里「停止投屏」紧跟车机名（竖放在卡底）：开始、停止只换字、上下不挪
  await load('preset=list&orient=landscape');
  const wideLook = () => page.eval(`(() => {
    const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const r = (e) => { const b = e.getBoundingClientRect(); return { left: b.left / s, right: b.right / s, top: b.top / s, bottom: b.bottom / s, width: b.width / s, height: b.height / s }; };
    const content = document.querySelector('#ios .content'), c = r(content), tab = r(document.querySelector('#ios .tabbar'));
    const b = document.querySelector('#ios .content .home-action'), group = r(b.closest('.group').querySelector('.list'));
    const p = document.querySelector('#ios .content .preview'), stats = document.querySelector('#ios .cast-card .stats');
    // 内容区去掉两边让给灵动岛的那一截
    const pad = parseFloat(getComputedStyle(content).paddingLeft) / 1, inner = { left: c.left + pad / s * s, right: c.right - pad / s * s };
    const out = { act: b.dataset.act, top: Math.round(r(b).top), inCard: !!b.closest('.cast-card'), card: [Math.round(group.left - inner.left), Math.round(group.width), Math.round(inner.right - group.right)], middle: Math.round((inner.left + inner.right) / 2 - group.right) };
    if (stats) out.statsBelowButton = r(stats).top >= r(b).bottom - 1;
    if (p) {
      const box = r(p), side = p.closest('.home-side'), sideCard = side?.querySelector('.side-card');
      out.preview = { inSide: !!side, inCard: !!p.closest('.cast-card'), size: [Math.round(box.width), Math.round(box.height)], leftOfMiddle: Math.round(box.left - (inner.left + inner.right) / 2),
        fits: box.top >= c.top - 0.5 && box.bottom <= tab.top + 0.5 && box.right <= inner.right + 0.5, top: Math.round(box.top),
        frame: sideCard ? [Math.round(box.left - r(sideCard).left), Math.round(r(sideCard).right - box.right)] : null, says: p.innerText.trim(),
        // 右边那张卡和左边那张卡：顶差多少、离那一栏两边各多远、底到没到标签栏
        cards: sideCard ? { tops: Math.round(r(sideCard).top - group.top), sides: [Math.round(r(sideCard).left - r(side).left), Math.round(r(side).right - r(sideCard).right)], gap: Math.round(r(sideCard).left - group.right), fits: r(sideCard).bottom <= tab.top + 0.5 } : null };
    }
    return out;
  })()`);
  const wideIdle = await wideLook();
  check(wideIdle.act === 'cast-pick' && wideIdle.card[1] === 460 && Math.abs(wideIdle.card[0] - wideIdle.card[2]) <= 1 && !wideIdle.preview,
    '横放、没在投：列表限宽（卡 460）、居中，不拉成一长条', JSON.stringify(wideIdle));
  await click(`#ios .content [data-act="cast-pick"][data-id*="192.168.43.77"]`, '横放：「开始投屏」');
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '横放：首页那一行原地说正在投屏', timeout: 10000 }));
  const wideLive = await wideLook();
  check(wideLive.act === 'stop' && wideLive.inCard && wideLive.top === wideIdle.top && wideLive.statsBelowButton === true,
    '横放：卡里的按钮紧跟车机名，开始、停止只换字、上下不挪；三行在它下面（横夹在支架上时不用滚就停得了）', JSON.stringify([wideIdle, wideLive]));
  check(wideLive.middle >= 0 && wideLive.preview?.inSide === true && wideLive.preview.inCard === false && wideLive.preview.leftOfMiddle >= 0 && wideLive.preview.fits === true
    && eq(wideLive.preview.frame, [12, 12]) && wideLive.preview.says.includes('轻点显示投屏画面'),
    '横放、正在投：左边是列表，预览在右边单独一栏（不在卡里），整幅在首屏里，底下一块圆角底、四周留 12', JSON.stringify(wideLive));
  // 右边那一栏也是一张分组列表的卡（= CastPreviewColumn）：和左边的卡齐头，横着占满那一栏；两张卡之间隔着各自的边
  check(wideLive.preview?.cards?.tops === 0 && eq(wideLive.preview.cards.sides, [0, 0]) && wideLive.preview.cards.gap === 32 && wideLive.preview.cards.fits === true,
    '横放、正在投：右边那张卡和左边的卡齐头、横着占满那一栏，两张卡之间隔 32（各自 16 的边）', JSON.stringify(wideLive.preview?.cards));
  // 下面几项量的是摆法：把原型的钟停住，免得量到一半它自己重画一遍
  await page.eval(`(() => { speed = 0; return 0; })()`);
  await sleep(150);
  // 预览照画面的比例在那一栏里尽量放大：宽的画面宽先到头，竖的画面高先到头，都不拉伸、不出屏
  const sideFit = async (size) => {
    await page.eval(`(() => { live.ui.cardRatio = ${JSON.stringify(size)}; live.emit(); })()`);
    await sleep(150);
    return (await wideLook()).preview;
  };
  const sideWide = await sideFit([1904, 672]), sideTall = await sideFit([1170, 2532]);
  check(!!sideWide && !!sideTall && sideWide.fits && sideTall.fits && Math.abs(sideWide.size[0] / sideWide.size[1] - 1904 / 672) < 0.03 && Math.abs(sideTall.size[0] / sideTall.size[1] - 1170 / 2532) < 0.03
    && sideWide.size[0] > sideTall.size[0] * 2 && sideTall.size[1] > sideWide.size[1] * 1.5,
    '右边那一栏的预览照比例尽量放大：宽的画面占满栏宽，竖的画面占满栏高，都不拉伸、不出首屏', JSON.stringify([sideWide, sideTall]));
  // 竖的画面比卡窄：在卡里居中；卡不跟着变窄（还是横着占满那一栏、和左边齐头），底不伸到标签栏后面
  check(eq(sideWide?.frame, [12, 12]) && sideTall?.frame?.[0] > 12 && Math.abs(sideTall.frame[0] - sideTall.frame[1]) <= 1 && sideTall.cards?.tops === 0 && eq(sideTall.cards?.sides, [0, 0]) && sideTall.cards?.fits === true,
    '右边那一栏：宽的画面占满卡宽；竖的画面在卡里居中，卡照旧齐头、占满那一栏、不出首屏', JSON.stringify([sideWide?.frame, sideTall?.frame, sideTall?.cards]));
  // 左边的列表自己滚，右边那一栏不跟着动
  const sideBefore = (await wideLook()).preview?.top;
  const scrolled = await page.eval(`(() => { const l = document.querySelector('#ios .home-list'); if (!l) return null; l.insertAdjacentHTML('beforeend', '<div style="height:600px"></div>'); l.scrollTop = 200; return l.scrollTop; })()`);
  const sideAfter = (await wideLook()).preview?.top;
  check(scrolled === 200 && sideBefore != null && sideAfter === sideBefore, '横放、正在投：左边的列表自己滚，右边的预览不跟着滚', JSON.stringify([scrolled, sideBefore, sideAfter]));
  // 特大字号：卡里每一行都变高，「停止投屏」紧跟车机名所以还在首屏；右边那一栏的预览不压矮（那一栏整个是它的）
  await load('preset=preview-home&speed=0&orient=landscape&dt=1.6');
  const wideLarge = await wideLook();
  check((await inFirstScreen('.content .home-action[data-act="stop"]')) === true && wideLarge.preview?.inSide === true && wideLarge.preview.fits && wideLarge.preview.size[1] > 84,
    '横放、特大字号：「停止投屏」不用滚就点得到；右边的预览不压矮', JSON.stringify(wideLarge));
  // 竖放不受影响：预览还在卡里，没有右边那一栏
  await load('preset=preview-home&speed=0');
  const tallLook = await page.eval(`JSON.stringify({ side: !!document.querySelector('#ios .home-side, #ios .home-narrow, #ios .content.wide-home'), inCard: !!document.querySelector('#ios .cast-card .preview') })`);
  check(tallLook === JSON.stringify({ side: false, inCard: true }), '竖放：预览照旧在卡里，没有右边那一栏、列表不限宽', tallLook);
  // 辅助字号下首页那一行（= CastStatusLabel）：图示和名字一行，那一句在下面占满整行、不截断，断行只落在两段之间。最大的两档
  // （AX4、AX5，原型里 dt ≥ 2.7）「停止投屏」紧跟车机名、在首屏里；小一些的辅助字号照旧在卡底
  const axRow = async (dt) => {
    await load(`preset=preview-home&speed=0&dt=${dt}`);
    return page.eval(`(() => { const r = document.querySelector('#ios .cast-card .home-row'); if (!r) return null; const s = r.querySelector('.s'), mark = r.firstElementChild, card = r.closest('.cast-card');
      const parts = [...s.querySelectorAll('.part')], range = document.createRange(), stop = card.querySelector('[data-act="stop"]'), tab = document.querySelector('#ios .tabbar');
      const split = parts.filter((part) => { range.selectNodeContents(part); return new Set([...range.getClientRects()].map((rect) => Math.round(rect.top))).size > 1; }).map((part) => part.innerText);
      return { text: s.innerText.replace(/\s+/g, ' ').trim(), cut: s.scrollHeight > s.clientHeight + 1 || s.scrollWidth > s.clientWidth + 1, split, lines: new Set(parts.map((part) => Math.round(part.getBoundingClientRect().top))).size,
        dotStays: parts.slice(0, -1).every((part) => part.innerText.trim().endsWith('·')) && !parts.at(-1).innerText.includes('·'),
        full: s.getBoundingClientRect().left <= mark.getBoundingClientRect().left + 1, below: s.getBoundingClientRect().top >= mark.getBoundingClientRect().bottom - 1,
        stopAfterRow: stop.previousElementSibling === r, stopOnScreen: stop.getBoundingClientRect().bottom <= tab.getBoundingClientRect().top + 0.5 }; })()`);
  };
  const axBiggest = await axRow('3.1');
  check(!!axBiggest && axBiggest.text === '正在投屏 · 1904 × 672' && axBiggest.cut === false && axBiggest.split.length === 0 && axBiggest.lines === 2 && axBiggest.full && axBiggest.below && axBiggest.dotStays,
    '最大一档字号：车机名那一行的状态在名字下面占满整行，「正在投屏 ·」「1904 × 672」各一行（「·」留在上一行末尾），不截断、哪一段都不拆开', JSON.stringify(axBiggest));
  check(!!axBiggest && axBiggest.stopAfterRow === true && axBiggest.stopOnScreen === true, '最大的两档字号：「停止投屏」紧跟车机名，不用滚就点得到', JSON.stringify(axBiggest));
  const axFourth = await axRow('2.7');
  check(!!axFourth && axFourth.cut === false && axFourth.split.length === 0 && axFourth.lines === 2 && axFourth.stopAfterRow === true && axFourth.stopOnScreen === true,
    '最大两档里小的那一档：一行放不下整句时从「·」后面断开，「1904 × 672」不拆成两半；「停止投屏」也紧跟车机名', JSON.stringify(axFourth));
  const axFirst = await axRow('1.6');
  check(!!axFirst && axFirst.cut === false && axFirst.split.length === 0 && axFirst.full && axFirst.below && axFirst.stopAfterRow === false,
    '小一些的辅助字号：那一行同样的摆法、不截断；「停止投屏」照旧在卡底', JSON.stringify(axFirst));
  // 没有「·」的整句话（没在投的那几句）不夹连字符、不包成一段：照平常的规矩折成几行，不截断、不撑出那一行
  const axSentence = async (hash) => {
    await load(hash);
    return page.eval(`(() => { const r = document.querySelector('#ios .home-row'); if (!r) return null; const s = r.querySelector('.s'), range = document.createRange(); range.selectNodeContents(s);
      const tops = new Set([...range.getClientRects()].filter((rect) => rect.width > 1).map((rect) => Math.round(rect.top)));
      return { text: s.innerText.trim(), parts: s.querySelectorAll('.part').length, lines: tops.size, inside: s.getBoundingClientRect().right <= r.getBoundingClientRect().right + 0.5 && s.scrollWidth <= s.clientWidth + 1 }; })()`);
  };
  const axIdle = await axSentence('preset=net-no-car&speed=0&dt=3.1');
  check(!!axIdle && axIdle.text === '已连接车机热点，未发现车机' && axIdle.parts === 0 && axIdle.lines >= 2 && axIdle.inside,
    '最大一档字号：没有「·」的整句话照平常折成几行，不截断、不撑出那一行', JSON.stringify(axIdle));
  const axIdleEnglish = await axSentence('preset=net-no-car&speed=0&dt=3.1&lang=en');
  check(!!axIdleEnglish && axIdleEnglish.parts === 0 && axIdleEnglish.lines >= 2 && axIdleEnglish.inside, '英文的整句话同样（断在词和词之间，不撑出那一行）', JSON.stringify(axIdleEnglish));
  // 特大字号下三行的值放开到三行：断行只落在两段之间（「·」留在上一行的末尾），不把「积压 39 毫秒」拆成两半
  await load('preset=preview-home&speed=0&dt=1.6');
  const partBreaks = await page.eval(`(() => {
    const out = [];
    for (const dd of document.querySelectorAll('#ios .cast-card .stats dd')) {
      const parts = [...dd.querySelectorAll('.part')], range = document.createRange();
      const split = parts.filter((part) => { range.selectNodeContents(part); return new Set([...range.getClientRects()].map((rect) => Math.round(rect.top))).size > 1; }).map((part) => part.innerText);
      const tops = parts.map((part) => Math.round(part.getBoundingClientRect().top));
      out.push({ stat: dd.dataset.stat, text: dd.innerText.replace(/\s+/g, ' ').trim(), parts: parts.length, lines: new Set(tops).size, split });
    }
    return out;
  })()`);
  const transportBreaks = partBreaks.find((x) => x.stat === 'transport');
  check(partBreaks.length === 3 && partBreaks.every((x) => x.split.length === 0) && transportBreaks.parts === 3 && transportBreaks.lines >= 2 && /^已发送 [\d,]+ 帧 · 丢帧 \d+ · 积压 \d+ 毫秒$/.test(transportBreaks.text),
    '特大字号：三行的值折行时只在两段之间断，哪一段都不拆成两半；字和原来一样', JSON.stringify(partBreaks));
  // 首页的结构：只有车载界面这一种内容源；首页只有选定协议的车机，一台一组：
  // 一行状态（点它进详情）、下面单独一行「开始投屏」。开始、停止时只换那一行按钮上的字，状态那一行还是两行、
  // 一样高，按钮也不挪位置；详情里有停止、读数和连接过程
  await load('preset=list');
  const bText = () => page.eval(`document.querySelector('#ios').innerText`);
  const carRow = `#ios .content [data-act="cast-pick"][data-id*="192.168.43.77"]`;
  check((await page.eval(`JSON.stringify(live.snap.sources)`)) === '["carplay.same-device"]', '内容源只有车载界面这一种');
  check((await page.eval(`document.querySelectorAll('#ios .content .home-row[data-id*="192.168.43.77"]').length`)) === 1, '同一台车机在首页只出现一次');
  const castTo = await page.eval(`[...document.querySelectorAll('#ios .content [data-act="cast-pick"]')].map((b) => b.dataset.id)`);
  check(castTo.length === 1 && castTo[0].includes('192.168.43.77'), '首页只有选定协议（EasyConn）的车机，车机浏览器不在这里', JSON.stringify(castTo));
  check(!(await page.eval(`!!document.querySelector('#ios .b-card, #ios .segc')`)), '首页没有状态卡、没有「投屏内容」，只有车机列表');
  const rowShape = async () => JSON.parse(await page.eval(`(() => {
    const r = document.querySelector('#ios .home-row'), b = document.querySelector('#ios .home-action');
    const box = (e) => (e ? e.getBoundingClientRect() : { top: 0, height: 0 });
    return JSON.stringify({ lines: r ? r.querySelectorAll('.rt > span').length : 0, line: r?.querySelector('.s')?.innerText ?? '', height: Math.round(box(r).height), rowTop: Math.round(box(r).top), buttonTop: Math.round(box(b).top), act: b?.dataset.act ?? '', label: b?.innerText.trim() ?? '' });
  })()`));
  const idleShape = await rowShape();
  check(idleShape.lines === 2 && idleShape.line === '未在投屏' && idleShape.act === 'cast-pick' && idleShape.label === '开始投屏', '没在投：名字和「未在投屏」两行，下面单独一行「开始投屏」', JSON.stringify(idleShape));
  await click(carRow, '「开始投屏」');
  check((await page.eval(`!document.querySelector('#ios .sys') && live.ui.castStack.length === 0`)) === true, '点「开始投屏」就开始投，不跳页');
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '首页那一行原地说正在投屏', timeout: 10000 }));
  const liveShape = await rowShape();
  check(liveShape.lines === 2 && liveShape.height === idleShape.height && liveShape.rowTop === idleShape.rowTop && liveShape.buttonTop > idleShape.buttonTop && liveShape.act === 'stop' && liveShape.label === '停止投屏',
    '投着：那一行还是两行、一样高、在原来的位置；按钮换成「停止投屏」，在卡的最底下——定下来的排法里点开始那一下卡展开、按钮下移这一次，之后不再动（见「合成一张卡」那几项；横放时不挪）', JSON.stringify([idleShape, liveShape]));
  check(!liveShape.line.includes('H.264'), '投着的那一行只写分辨率和帧率，编码格式在详情里', liveShape.line);
  // 旁白：屏上的「 · 」「帧/秒」「—」给旁白换成停顿、写全的单位、「暂无」，同 CastCopy.spoken
  const spokenRow = await page.eval(`document.querySelector('#ios .home-row')?.getAttribute('aria-label') ?? ''`);
  check(spokenRow.includes('正在投屏') && !spokenRow.includes('·') && !spokenRow.includes('帧/秒'), '旁白：投着的那一行不念「·」和「帧/秒」里的斜杠', spokenRow);
  const spokenSamples = await page.eval(`[spoken('正在投屏 · 1904 × 672 · 60 帧/秒'), spoken('6.2 Mbps · 积压 12 KB'), spoken('—'), spoken('KBox · 3 KB')]`);
  check(JSON.stringify(spokenSamples) === JSON.stringify(['正在投屏，1904 乘 672，60 帧每秒', '6.2 兆比特每秒，积压 12 千字节', '暂无', 'KBox，3 千字节']),
    '旁白：单位写全、只认整个词，拿不到的「—」说「暂无」（同 CastCopy.spoken）', JSON.stringify(spokenSamples));
  await click(`#ios .home-row`, '那一行（进详情）');
  const detailText = await bText();
  check(['停止投屏', '车载界面', '连接诊断', '投屏记录'].every((t) => detailText.includes(t)) && !['分辨率', '连接过程', '查看日志'].some((t) => detailText.includes(t)),
    '详情主屏：停止、本车设置、「连接诊断」「投屏记录」两行入口；读数、连接过程、日志不在这一屏', detailText.slice(0, 200));
  const liveSummary = await page.eval(`document.querySelector('#ios [data-diagnostics-summary]')?.innerText.trim() ?? ''`);
  check(liveSummary === '4 步正常', '详情主屏：「连接诊断」那一行右边一句概要，投着、四段都做完是「4 步正常」', liveSummary);
  await click(`#ios [data-act="open-diagnostics"]`, '「连接诊断」');
  const diagnosticsText = await bText();
  check(['连接诊断', '分辨率', '连接过程', '准备连接', '传输画面', '查看日志', '复制本次原始记录'].every((t) => diagnosticsText.includes(t)) && !diagnosticsText.includes('停止投屏'),
    '「连接诊断」二级页：读数、连接过程（四段）、日志、复制原始记录；这一页没有「停止投屏」', diagnosticsText.slice(0, 300));
  await click(`#ios [data-act="back"]`, '回到详情');
  check((await bText()).includes('停止投屏') && (await page.eval(`live.ui.castStack.join()`)) === 'session', '从「连接诊断」返回是详情主屏', await page.eval(`live.ui.castStack.join()`));
  await click(`#ios [data-act="back"]`, '回到首页');
  await click(`#ios .home-action[data-act="stop"]`, '那台车下面的「停止投屏」');
  const stoppedShape = await rowShape();
  check(stoppedShape.act === 'cast-pick' && stoppedShape.height === idleShape.height && stoppedShape.buttonTop === idleShape.buttonTop,
    '停止后回到「开始投屏」，高度和位置都不变', JSON.stringify(stoppedShape));
  // 好几台车机：每台一组、按钮跟着自己那一台；正在投一台时别的「开始投屏」是灰的；
  // 刚投的那台成了「上次用过的」、投着的时候又冒出来一台，屏幕上的先后和位置都不变
  const groups = async () => JSON.parse(await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .home-row')].map((r) => {
    const b = r.parentElement.querySelector('.home-action');
    return { name: r.querySelector('.t').innerText, top: Math.round(r.getBoundingClientRect().top), act: b?.dataset.act, disabled: !!b?.disabled };
  }))`));
  await load('preset=cars-two');
  const twoIdle = await groups();
  check(twoIdle.length === 2 && twoIdle.every((g) => g.act === 'cast-pick' && !g.disabled), '两台车机：各自一组，各有自己的「开始投屏」', JSON.stringify(twoIdle));
  await click(`#ios .content [data-act="cast-pick"][data-id*="192.168.43.77"]`, '“我的车”下面的「开始投屏」');
  await soft(page.waitFor(`[...document.querySelectorAll('#ios .home-row')].some((r) => r.innerText.includes('正在投屏'))`, { what: '那一台在投', timeout: 10000 }));
  const twoLive = await groups();
  check(JSON.stringify(twoLive.map((g) => [g.name, g.top])) === JSON.stringify(twoIdle.map((g) => [g.name, g.top])),
    '投起来以后两组的先后和位置都不变（刚投的那台成了上次用过的，也不挤到最前）', JSON.stringify([twoIdle, twoLive]));
  const mineLive = twoLive.find((g) => g.name === '我的车'), otherLive = twoLive.find((g) => g.name !== '我的车');
  check(mineLive?.act === 'stop' && otherLive?.act === 'cast-pick' && otherLive.disabled === true, '正在投一台：它下面是「停止投屏」，另一台的「开始投屏」是灰的', JSON.stringify(twoLive));
  await load('preset=home-casting');
  const castingAlone = await groups();
  await page.eval(`(() => { live.setCarOnline('family', true); live.advance(800); live.emit(); })()`);
  await sleep(300);
  const newcomer = await groups();
  check(newcomer.length === 2 && newcomer[0].name === castingAlone[0].name && newcomer[0].top === castingAlone[0].top && newcomer[1].name === '家里的车',
    '投着的时候又冒出来一台：排在后面，正在投的那一组不被挤走', JSON.stringify([castingAlone, newcomer]));
  // 没有「投屏车载界面」开关：有证书就能投
  await load('preset=settings');
  check(!(await page.eval(`!!document.querySelector('#ios [data-act="toggle-incar"], #ios [data-act="toggle-carlife"]')`)), '设置里没有「投屏车载界面」「另一种车机连接方式」这两个开关');
  check(!(await page.eval(`!!document.querySelector('#ios [data-id="help-menu"], #ios [data-id="firstdrive"], #ios [data-id="faq"]')`)), '设置里没有故障排查、上车检查清单');
  // 设置页没有「车机热点」那一组：每台车机的热点在它自己的详情里看、改、清
  const settingsRows = JSON.parse(await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content .row .t')].map((t) => t.innerText.trim()))`));
  check(!(await page.eval(`!!document.querySelector('#ios [data-act="open-wifi"]')`)) && settingsRows.length > 5 && !settingsRows.includes('车机热点') && !(await text()).includes('每台车机分别保存'),
    '设置里没有「车机热点」那一组（各台车机的在它的详情里）', JSON.stringify(settingsRows));
  // 车机热点的表单，从这台车机的详情「车载界面」那一组的那一行点开：那一行右边是存着的名称（没存「未设置」）加 >；
  // 表单：名称、密码、保存；存好表单收起、那一行写名称；再点开时密码栏带着存着的那个密码（遮着，点眼睛能看），有清除
  await click(`#ios [data-act="tab"][data-id="cast"]`, '回到「投屏」');
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点「我的车」那一行进详情');
  const wifiRow = () => page.eval(`document.querySelector('#ios [data-act="open-wifi"] .trail')?.innerText.trim() ?? null`);
  const wifiOpen = () => page.eval(`!!document.querySelector('#ios [data-wifi="name"]')`);
  const wifiRowName = await page.eval(`document.querySelector('#ios [data-act="open-wifi"] .t')?.innerText.trim() ?? null`);
  check(wifiRowName === '车机热点' && (await wifiRow()) === '未设置' && !(await wifiOpen()),
    '详情「车载界面」里「车机热点」是一行：没存时写「未设置」，表单不在页上', JSON.stringify([wifiRowName, await wifiRow()]));
  await click(`#ios [data-act="open-wifi"]`, '详情里的「车机热点」那一行');
  // 表单是点了之后才画出来的：那一栏在了再填（等不到是真的没有，照旧抛错）
  const typeWifi = async (field, value) => {
    await page.waitFor(`document.querySelector('#ios [data-wifi="${field}"]') !== null`, { what: `热点表单里的「${field}」那一栏`, timeout: 10000 });
    return page.eval(`(() => { const el = document.querySelector('#ios [data-wifi="${field}"]'); el.focus(); el.value = ${JSON.stringify(value)}; el.dispatchEvent(new Event('input', { bubbles: true })); })()`);
  };
  const wifiState = async () => JSON.parse(await page.eval(`JSON.stringify({ save: !document.querySelector('#ios [data-act="wifi-save"]')?.disabled, clear: !!document.querySelector('#ios [data-act="wifi-clear"]'), problem: document.querySelector('#ios [data-wifi-problem]')?.innerText ?? '', placeholder: document.querySelector('#ios [data-wifi="password"]')?.placeholder, name: document.querySelector('#ios [data-wifi="name"]')?.value })`));
  const untouched = { save: false, clear: false, problem: '', placeholder: '此热点的密码', name: '' };
  check((await text()).includes('请填写此车机热点的名称和密码，可在车机的热点设置中查看。') && (await text()).includes('名称须与手机「设置 › 无线局域网」中显示的完全一致。') && eq(await wifiState(), untouched), '车机热点的表单：名称必填、密码可空，页脚两句直说填哪一个', JSON.stringify(await wifiState()));
  await typeWifi('name', '车机热点');
  check(eq(await wifiState(), { ...untouched, save: true, problem: '未填写密码，将按无密码网络保存。车机热点通常设有密码；密码有误时手机会断开 Wi‑Fi，投屏无法开始。', name: '车机热点' }),
    '填了名称、密码空着：照样能存，但提醒会按没有密码的网络保存', JSON.stringify(await wifiState()));
  await typeWifi('password', '1234');
  check(eq(await wifiState(), { ...untouched, problem: '密码至少 8 位；无密码的网络请留空。', name: '车机热点' }), '密码不到 8 位：不能保存，页脚说一句', JSON.stringify(await wifiState()));
  await typeWifi('password', '12345678');
  const passwordField = () => page.eval(`JSON.stringify({ type: document.querySelector('#ios [data-wifi="password"]').type, value: document.querySelector('#ios [data-wifi="password"]').value })`);
  await click(`#ios [data-act="wifi-reveal"]`, '「显示密码」');
  check((await passwordField()) === JSON.stringify({ type: 'text', value: '12345678' }), '点眼睛：正在填的密码显示出来（车机热点的密码是随机串）', await passwordField());
  await click(`#ios [data-act="wifi-reveal"]`, '「隐藏密码」');
  check(JSON.parse(await passwordField()).type === 'password', '再点：藏回去', await passwordField());
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  check(!(await wifiOpen()) && (await wifiRow()) === '车机热点', '存好表单收起，那一行写存着的名称', String(await wifiRow()));
  await click(`#ios [data-act="open-wifi"]`, '再点开「车机热点」');
  // 再点开时密码栏带着存着的那个密码，默认遮着；没动过没有可存的
  check(eq(await wifiState(), { ...untouched, clear: true, name: '车机热点' }) && (await passwordField()) === JSON.stringify({ type: 'password', value: '12345678' }),
    '再点开：密码栏带着存着的密码、遮着，没动过不能存，多了「清除」', JSON.stringify([await wifiState(), await passwordField()]));
  await click(`#ios [data-act="wifi-reveal"]`, '「显示密码」');
  check((await passwordField()) === JSON.stringify({ type: 'text', value: '12345678' }), '点眼睛：存着的密码明文显示出来', await passwordField());
  // 栏里是什么就存什么：只改名称，带着栏里那个密码一起存；把密码删空，就是按没有密码的网络存，提醒一句
  await typeWifi('name', '车机热点 2');
  check(eq(await wifiState(), { ...untouched, save: true, clear: true, name: '车机热点 2' }), '只改名称：能存，密码还在栏里，不说没填', JSON.stringify(await wifiState()));
  await typeWifi('name', '车机热点');
  await typeWifi('password', '');
  check(eq(await wifiState(), { ...untouched, save: true, clear: true, problem: '未填写密码，将按无密码网络保存。车机热点通常设有密码；密码有误时手机会断开 Wi‑Fi，投屏无法开始。', name: '车机热点' }),
    '把存着的密码删空：能存（按没有密码的网络），提醒一句——不是「密码不动」', JSON.stringify(await wifiState()));
  await typeWifi('password', '12345678');
  check(eq(await wifiState(), { ...untouched, clear: true, name: '车机热点' }), '改回原样：又没有可存的', JSON.stringify(await wifiState()));
  await click(`#ios [data-act="wifi-reveal"]`, '「隐藏密码」');
  await click(`#ios [data-act="wifi-clear"]`, '「清除车机热点信息」');
  const clearSheet = await page.eval(`document.querySelector('#ios .asheet')?.innerText ?? ''`);
  check(clearSheet.includes('已保存的车机热点名称和密码将从本机删除。') && clearSheet.includes('清除车机热点信息') && clearSheet.includes('取消'), '清除前先确认，只说后果（规范第 7 条）', clearSheet);
  await click(`#ios .asheet [data-act="dialog-cancel"]`, '确认框里的「取消」');
  check(eq(await wifiState(), { ...untouched, clear: true, name: '车机热点' }) && JSON.parse(await passwordField()).value === '12345678', '取消了就什么都没清', JSON.stringify(await wifiState()));
  await click(`#ios [data-act="wifi-clear"]`, '「清除车机热点信息」');
  await click(`#ios [data-act="dialog-wifi-clear"]`, '确认框里的「清除车机热点信息」');
  check(!(await wifiOpen()) && (await wifiRow()) === '未设置', '清除后表单收起，那一行回到「未设置」', String(await wifiRow()));
  await click(`#ios [data-act="open-wifi"]`, '再点开「车机热点」');
  check(eq(await wifiState(), untouched), '清除后回到没填过的样子', JSON.stringify(await wifiState()));
  await typeWifi('name', 'Mia’s iPhone');
  check(eq(await wifiState(), { ...untouched, save: true, problem: '名称中含有弯引号或长破折号，请确认与「设置 › 无线局域网」中显示的完全一致。', name: 'Mia’s iPhone' }),
    '名称里有弯引号（系统的智能标点换的）：提醒一句，照样能存', JSON.stringify(await wifiState()));
  await typeWifi('name', 'Mia’s iPhone ');
  check(eq(await wifiState(), { ...untouched, save: true, problem: '名称的开头或末尾有空格，请确认与「设置 › 无线局域网」中显示的完全一致。', name: 'Mia’s iPhone ' }),
    '名称末尾有空格（点联想词时系统补的）：提醒一句、照样能存，和弯引号都有时先说空格', JSON.stringify(await wifiState()));
  await typeWifi('name', '');
  await page.eval(`document.activeElement?.blur()`);
  await click(`#ios [data-act="sheet-cancel"]`, '表单的「取消」');
  check(!(await wifiOpen()) && (await wifiRow()) === '未设置', '取消就收起，什么都没存', String(await wifiRow()));
  const sheetTitle = () => page.eval(`document.querySelector('#ios .sheet .nav-title')?.innerText.trim() ?? ''`);
  const wifiRowTitle = () => page.eval(`document.querySelector('#ios [data-act="open-wifi"] .t')?.innerText.trim() ?? null`);
  const fillWhy = '手机已连接车机热点时无需填写。填写后，开始投屏时如手机未连接车机热点，将由系统自动连接。';
  // 车机浏览器的「投屏 Wi‑Fi」（= CastCopy 里 browser… 那一组）：它存的不是车机的热点，是投屏时手机连的那个 Wi‑Fi，句句不说「车机热点」。
  // 用户自己点开始、手机此刻连的不是它时系统自己换过去（最多 30 秒），那一行带上它的名称；自动连接不替用户换网
  const browserHome = async () => JSON.parse(await page.eval(`JSON.stringify({ row: [document.querySelector('#ios .content .home-row .t')?.innerText.trim(), document.querySelector('#ios .content .home-row .s')?.innerText.trim()], actions: [...document.querySelectorAll('#ios .content .home-action')].map((b) => b.innerText.trim()) })`));
  const loadBrowser = async (preset) => {
    await load(`preset=${preset}&speed=0`);
    await page.waitFor(`typeof live !== 'undefined' && live.preset === ${JSON.stringify(preset)}`, { what: preset });
    await sleep(300);
  };
  await loadBrowser('browser-wifi-needed');
  check(eq(await browserHome(), { row: ['车机浏览器', '尚未设置投屏 Wi‑Fi'], actions: ['设置投屏 Wi‑Fi'] }) && !(await text()).includes('车机热点'),
    '车机浏览器、手机连着 Wi‑Fi、没存过：那一行「尚未设置投屏 Wi‑Fi」，按钮「设置投屏 Wi‑Fi」，不说「车机热点」', JSON.stringify(await browserHome()));
  await page.eval(`document.querySelector('#ios .content .home-row')?.click()`);
  await sleep(300);
  check((await wifiRowTitle()) === '投屏 Wi‑Fi' && (await wifiRow()) === '未设置' && !(await text()).includes('车机热点'), '它的详情「车载界面」里那一行也叫「投屏 Wi‑Fi」，没存「未设置」', JSON.stringify([await wifiRowTitle(), await wifiRow()]));
  await loadBrowser('browser-wifi-needed');
  await click(`#ios .content .home-action`, '「设置投屏 Wi‑Fi」');
  const browserForm = await text();
  check((await sheetTitle()) === '投屏 Wi‑Fi' && (await wifiState()).placeholder === '此 Wi‑Fi 的密码' && browserForm.includes('请填写投屏时手机连接的 Wi‑Fi 的名称和密码') && browserForm.includes('如手机未连接该 Wi‑Fi，系统将自动切换。') && !browserForm.includes(fillWhy) && !browserForm.includes('此车机热点'),
    '它的表单：标题「投屏 Wi‑Fi」、占位「此 Wi‑Fi 的密码」，页脚说填投屏时连的那个 Wi‑Fi、没连着时系统会自动切换；不说车机热点那两句', JSON.stringify([await sheetTitle(), (await wifiState()).placeholder]));
  await typeWifi('name', 'Home-5G');
  check((await wifiState()).problem === '未填写密码，将按无密码网络保存。密码有误时手机会断开 Wi‑Fi，投屏无法开始。', '密码空着的提醒也不提「车机热点通常设有密码」', (await wifiState()).problem);
  await typeWifi('name', '');
  await page.eval(`document.activeElement?.blur()`);
  await click(`#ios [data-act="sheet-cancel"]`, '表单的「取消」');
  await loadBrowser('browser-switching');
  check(eq(await browserHome(), { row: ['车机浏览器', '正在连接“Home-5G”'], actions: ['停止投屏'] }), '用户点了开始、存着的不是手机此刻连的那个：那一行「正在连接“Home-5G”」（带名称），能停', JSON.stringify(await browserHome()));
  await page.eval(`document.querySelector('#ios .content .home-row')?.click()`);
  await sleep(300);
  check((await text()).includes('手机正在连接此 Wi‑Fi，最多等 30 秒；连接后将自动开始投屏。'), '详情里说最多等 30 秒、连上自动开始');
  await loadBrowser('browser-fail-wifi');
  check(eq(await browserHome(), { row: ['车机浏览器', '未能连接“Home-5G”'], actions: ['修改投屏 Wi‑Fi'] }), '到点没连上：那一行「未能连接“Home-5G”」，按钮「修改投屏 Wi‑Fi」', JSON.stringify(await browserHome()));
  await click(`#ios .content .home-action`, '「修改投屏 Wi‑Fi」');
  await click(`#ios [data-act="wifi-clear"]`, '「清除投屏 Wi‑Fi 信息」');
  const browserClear = await page.eval(`document.querySelector('#ios .asheet')?.innerText ?? ''`);
  check(browserClear.includes('已保存的 Wi‑Fi 名称和密码将从本机删除。') && browserClear.includes('清除投屏 Wi‑Fi 信息') && !browserClear.includes('车机热点'), '清除前的确认也说的是 Wi‑Fi，不是车机热点', browserClear);
  await click(`#ios .asheet [data-act="dialog-cancel"]`, '确认框里的「取消」');
  await click(`#ios [data-act="sheet-cancel"]`, '表单的「取消」');
  await page.eval(`document.querySelector('#ios .content .home-row')?.click()`);
  await sleep(300);
  check((await text()).includes('请核对此处保存的 Wi‑Fi 名称和密码，并确认该 Wi‑Fi 在附近，然后重试。'), '详情里的建议：核对存着的名称和密码、确认它在附近');
  await page.eval(`(() => { live.store.wifis = {}; live.ui.castStack = []; live.emit(); return 1; })()`);
  await sleep(200);
  check((await browserHome()).row[1] === '手机未能连接保存的投屏 Wi‑Fi', '名称读不到时那一句不带名称：「手机未能连接保存的投屏 Wi‑Fi」', JSON.stringify(await browserHome()));
  await loadBrowser('browser-held-mismatch');
  check(eq(await browserHome(), { row: ['车机浏览器', '投屏 Wi‑Fi 不一致，未自动连接'], actions: ['开始投屏'] }), '自动连接见名称对不上、按着不连：那一行说「投屏 Wi‑Fi 不一致，未自动连接」，按钮还是「开始投屏」（手动开的会自己换网），不锁成改 Wi‑Fi', JSON.stringify(await browserHome()));
  await page.eval(`document.querySelector('#ios .content .home-row')?.click()`);
  await sleep(300);
  check((await text()).includes('自动连接不会切换 Wi‑Fi。请手动开始投屏，或修改此处保存的投屏 Wi‑Fi。') && !(await page.eval(`!!document.querySelector('#ios .detail-head ~ [data-act="open-wifi-settings"]')`)),
    '详情里那一句说自动连接不换网、手动开始或者改存着的那一份；顶上不给改 Wi‑Fi 的按钮');
  // 自动连接的那一遍因为名称不一致没投成、失败还留在那一行上（= CastPresentation：车机浏览器的 wifiNameMismatch 不锁成改 Wi‑Fi）：
  // 首页那一行留着「重试」（用户自己点的会换网）；详情里「重试」是主的、在前，「修改投屏 Wi‑Fi」在后、次要色
  await loadBrowser('browser-fail-mismatch');
  check(eq(await browserHome(), { row: ['车机浏览器', '投屏 Wi‑Fi 与当前网络不一致'], actions: ['重试'] }), '车机浏览器因为名称不一致没投成：那一行「投屏 Wi‑Fi 与当前网络不一致」，按钮还是「重试」，不换成改 Wi‑Fi', JSON.stringify(await browserHome()));
  await page.eval(`document.querySelector('#ios .content .home-row')?.click()`);
  await sleep(300);
  const mismatchButtons = JSON.parse(await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content .btn-row')].map((b) => [b.innerText.trim(), b.classList.contains('quiet')]))`));
  check(eq(mismatchButtons.slice(0, 2), [['重试', false], ['修改投屏 Wi‑Fi', true]]), '它的详情里「重试」是主的、在前，「修改投屏 Wi‑Fi」在后、次要色', JSON.stringify(mismatchButtons));
  await load('preset=settings');
  const protoRow = `#ios [data-act="push"][data-id="protocol"]`;
  check((await page.eval(`[document.querySelector('#ios .content .row')?.dataset.id, document.querySelector(${JSON.stringify(protoRow)} + ' .trail')?.innerText.trim()].join(' ')`)) === 'protocol EasyConn', '设置最上面是「投屏协议」，默认 EasyConn', String(await page.eval(`document.querySelector(${JSON.stringify(protoRow)})?.outerHTML.slice(0, 300)`)));
  await click(protoRow, '「投屏协议」');
  check((await page.eval(`[...document.querySelectorAll('#ios [data-act="protocol"]')].map((b) => b.innerText.trim()).join(',')`)) === 'EasyConn,CL,浏览器', '下拉三项：EasyConn、CL、浏览器（第一种写协议名，另一种车机协议只写简写）');
  const tick = await page.eval(`JSON.stringify([...document.querySelectorAll('#ios [data-act="protocol"]')].map((b) => { const s = b.querySelector('.trail svg'); return s ? Math.round(s.getBoundingClientRect().width) : 0; }))`);
  check(/^\[[1-9]\d*,0,0\]$/.test(tick) && (await text()).includes('CL：另一种车机投屏应用'), '选中的那一项有看得见的对勾（量了大小），页脚说清三项各是什么', tick);
  await click(`#ios [data-act="protocol"][data-id="browser.receiver"]`, '选「浏览器」');
  await click(`#ios [data-act="tab"][data-id="cast"]`, '回到「投屏」');
  check((await bText()).includes('开始投屏') && !(await page.eval(`!!document.querySelector('#ios .content [data-id*="192.168.43.77"]')`)), '选了浏览器：首页只有「开始投屏」，不找车机');
  // 选 CL：车机一台一组，「自动搜索车机」也是 CL 的连法，排在车机后面；车机都不在时它跟在「正在搜索车机」后面（= CastHome.fallbacks）
  const homeGroups = () => page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content .group')].map((g) => g.querySelector('.home-row .t, .row .t')?.innerText.trim() + '｜' + (g.querySelector('.home-row .s')?.innerText.trim() ?? '')))`);
  await load('preset=cl-home');
  const clGroups = JSON.parse(await homeGroups());
  check(eq(clGroups, ['车机 192.168.43.80｜未在投屏', '自动搜索车机（实验性）｜连接首个响应的车机']) && !!(await page.eval(`document.querySelector('#ios .content [data-act="cast-pick"][data-id*="carlife:auto"]')`)),
    '选 CL：车机一台一组，「自动搜索车机」也在、排在车机后面，下面有「开始投屏」', JSON.stringify(clGroups));
  await page.eval(`live.world.cars.carlifeCar.online = false; live.boot(); live.startDiscovery(); live.advance(600); live.ui.tab = 'cast'; live.ui.castStack = []; live.emit();`);
  await sleep(300);
  const clAlone = JSON.parse(await homeGroups());
  check(clAlone.length === 2 && clAlone[0].startsWith('正在搜索车机') && clAlone[1] === '自动搜索车机（实验性）｜连接首个响应的车机',
    '选 CL、车机都不在：「正在搜索车机」下面还有「自动搜索车机」可以点（车机自己不来查询时也有得连）', JSON.stringify(clAlone));
  await load('preset=home-casting');
  await click(`#ios [data-act="tab"][data-id="settings"]`, '投着的时候去设置');
  check(!(await page.eval(`!!document.querySelector(${JSON.stringify(protoRow)})`)) && (await text()).includes('正在投屏，停止后可更改。'), '投着的时候「投屏协议」是灰的，说停止后可更改');
  // 带着证书的包里首页不显示任何证书状态：车机那几行都能点
  await load('preset=list');
  check(!(await bText()).includes('MFi 证书') && (await page.eval(`document.querySelectorAll('#ios .content button.row[disabled]').length`)) === 0, '带着证书的包里首页没有证书相关的卡片，车机那几行都能点');
  // 投屏内容没能开始：详情说清原因和建议，不说「已中断」
  await load('preset=fail-content');
  const contentFail = await bText();
  check(contentFail.includes('投屏内容未能开始') && contentFail.includes('请在「设置 › 诊断信息」中导出诊断信息') && !contentFail.includes('请确认 MFi 证书可用'), '投屏内容没能开始，详情写原因和建议（说不出具体原因时叫人导出诊断，不指向证书）', contentFail.slice(0, 200));
  check(!contentFail.includes('已中断') && !(await page.eval(`!!document.querySelector('#ios [data-act="help"]')`)), '投屏内容没能开始，不说「已中断」，没有「故障排查」', contentFail.slice(0, 120));
  // 换场景时等新页面真的停在这个场景上再读（机器忙时重新加载会慢于 load 里固定的等待）
  const loadPreset = async (preset) => {
    await load(`preset=${preset}`);
    await page.waitFor(`typeof live !== 'undefined' && live.preset === ${JSON.stringify(preset)}`, { what: preset });
    await sleep(400);
  };
  // 先填 Wi‑Fi（= CastPresentation.castsOverWiFi）：手机连着 Wi‑Fi、设置里没填时，那一行写「需要先设置 Wi‑Fi」，
  // 按钮换成「设置车机热点」，点了到设置；存好回来就是「开始投屏」。只开着个人热点（默认）时走热点、不带 Wi‑Fi，照旧；
  // 热点和 Wi‑Fi 都开着时走 Wi‑Fi，也要先填
  await load('preset=list');
  check((await bText()).includes('开始投屏') && !(await bText()).includes('尚未设置车机热点'), '只开着个人热点（走热点、不带 Wi‑Fi）：照旧能开始');
  await page.eval(`live.world.addresses = 'both'; live.startDiscovery(); live.advance(800); live.emit();`);
  await sleep(300);
  check((await bText()).includes('尚未设置车机热点'), '热点和 Wi‑Fi 都开着：走 Wi‑Fi，也要先填 Wi‑Fi', (await bText()).slice(0, 200));
  await page.eval(`live.world.addresses = 'wifi'; live.startDiscovery(); live.advance(800); live.emit();`);
  await sleep(300);
  const wifiFirst = await bText();
  check(wifiFirst.includes('尚未设置车机热点') && wifiFirst.includes('设置车机热点') && !wifiFirst.includes('开始投屏'),
    '只连着 Wi‑Fi、设置里没填：那一行说要先设置 Wi‑Fi，按钮换成去设置', wifiFirst.slice(0, 200));
  await click(`#ios .content .home-action[data-act="open-wifi-settings"]`, '首页的「设置车机热点」');
  check((await page.eval(`live.ui.tab`)) === 'cast' && (await page.eval(`live.ui.sheet?.kind ?? ''`)) === 'wifi' && (await wifiOpen()), '点了就地弹出 Wi‑Fi 的表单，不换标签');
  await typeWifi('name', '车机热点');
  await typeWifi('password', '12345678');
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  await click(`#ios [data-act="tab"][data-id="cast"]`, '回到「投屏」');
  check((await bText()).includes('停止投屏') && !(await bText()).includes('尚未设置车机热点'), '存好就直接开始投那一台（他点的本来就是开始）', (await bText()).slice(0, 160));
  // 车载界面等了 15 秒还没画面（= CastViewModel.waitedForInCar）：那一行和详情换成关开一次 Wi‑Fi 的提示，按钮照旧是「停止投屏」。
  // 这一句只对「手机连着 Wi‑Fi」说（= CastPresentation.phoneIsOnWiFi）：只开着个人热点（原型的默认）时等够了也照旧说在等——
  // 走那一档时屏上等到的要是「可关开一次 Wi‑Fi」，而手机根本没连 Wi‑Fi，那一句就说错了
  const waitForInCar = async (addresses) => {
    await load('preset=list');
    await page.eval(`(() => { live.world.addresses = ${JSON.stringify(addresses)}; live.startDiscovery(); live.advance(800); live.world.phoneSlow = true; const r = live.snap.receivers.rows.find((x) => x.id.includes('192.168.43.77')); live.cast(r); live.advance(1100); live.ui.tab = 'cast'; live.ui.castStack = []; live.emit(); })()`);
    await sleep(300);
  };
  await waitForInCar('hotspot');
  await page.eval(`live.advance(15000); live.emit();`);
  await sleep(300);
  const hotspotWaited = await bText();
  check(hotspotWaited.includes('已连接，正在等待车载界面') && !hotspotWaited.includes('Wi‑Fi 后重新打开') && hotspotWaited.includes('停止投屏'),
    '只开着个人热点、等了 15 秒：照旧说在等车载界面，不叫人关开 Wi‑Fi（手机没连 Wi‑Fi）', hotspotWaited.slice(0, 160));
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点那一行进详情');
  check(!(await bText()).includes('控制中心'), '只开着个人热点：详情里也不说怎么关开 Wi‑Fi', (await bText()).slice(0, 200));
  await waitForInCar('wifi');
  const waitingRow = await bText();
  check(waitingRow.includes('已连接，正在等待车载界面') && !waitingRow.includes('关闭 Wi‑Fi 后重新打开'), '刚开始等车载界面：照旧说在等', waitingRow.slice(0, 160));
  // 连着 Wi‑Fi 时源先自己踢一次 Wi‑Fi（+2.5 到 +4.3 秒），重新连上之后再等 15 秒才给这一句
  await page.eval(`live.advance(20000); live.emit();`);
  await sleep(300);
  const hintedRow = await bText();
  check(hintedRow.includes('仍在等待：可关闭 Wi‑Fi 后重新打开') && hintedRow.includes('停止投屏'), '等了 15 秒还没画面：那一行提示关开一次 Wi‑Fi，按钮照旧是「停止投屏」', hintedRow.slice(0, 160));
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点那一行进详情');
  check((await bText()).includes('打开控制中心，关闭 Wi‑Fi，两秒后重新打开，期间请勿离开 CastLink'), '详情里说怎么关开：用控制中心、不离开 App', (await bText()).slice(0, 200));
  // 只连着 Wi‑Fi、填好了名称和密码，手机第一次用这个网（= SourceActivity.isReconnectingWiFi）：源请手机来连 2.5 秒没来，让手机重新连一次
  // Wi‑Fi。那一两秒那一行说在做这个、详情说不用操作，不提示关开；连完手机来了，出画面
  await load('preset=wifi-rejoin&speed=0');
  const rejoining = await bText();
  // 那一句比整句：只看「包含」的话，句子后面多出几个字（长到那一行放不下）也看不出来
  const rejoiningLine = await page.eval(`document.querySelector('#ios .content .home-row .rt .s')?.innerText.trim() ?? null`);
  check(rejoiningLine === '正在重新连接 Wi‑Fi，可能需半分钟' && rejoining.includes('停止投屏') && !rejoining.includes('关闭 Wi‑Fi 后重新打开'),
    '源正在让手机重新连 Wi‑Fi：那一行说在做这个，按钮照旧是「停止投屏」', `${rejoiningLine}｜${rejoining.slice(0, 160)}`);
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点那一行进详情');
  check((await bText()).includes('手机的 Wi‑Fi 会断开并自动重新连接，车机热点可能需要半分钟以上，请稍候无需操作。'), '详情里说手机会断开、自己连回来，车机热点上可能要半分钟以上，不用操作', (await bText()).slice(0, 200));
  // 车机那一种：踢的时候接收端歇着，连回来再连，连上了才回到「正在等待车载界面」
  await page.eval(`live.advance(1500); live.emit();`);
  await sleep(300);
  check((await bText()).includes('已连接，正在等待车载界面'), '连完了、车机连回来了、手机还没来：回到「正在等待车载界面」', (await bText()).slice(0, 160));
  await page.eval(`live.advance(1500); live.emit();`);
  await sleep(300);
  check((await bText()).includes('正在投屏'), '手机来了：出画面', (await bText()).slice(0, 160));
  // 连过了手机还是不来：等够 15 秒照样提示关开
  await load('preset=wifi-rejoin&speed=0');
  await page.eval(`live.world.phoneSlow = true; live.stopCasting(); live.cast(live.snap.receivers.rows.find((r) => r.peer.identity === 'HU-0001')); live.advance(3900); live.emit();`);
  await sleep(300);
  check((await bText()).includes('正在重新连接 Wi‑Fi，可能需半分钟'), '手机迟迟不来时也先重新连一次 Wi‑Fi', (await bText()).slice(0, 160));
  // 15 秒从车机连回来、又在等车载界面的那一刻重新算（= CastViewModel.followInCarWait：离开 .starting 就收起）
  await page.eval(`live.advance(16500); live.emit();`);
  await sleep(300);
  check((await bText()).includes('仍在等待：可关闭 Wi‑Fi 后重新打开'), '连过了手机还是没来，等够 15 秒：照样提示关开', (await bText()).slice(0, 160));
  // 告别没送到、车机等满 10 秒才放手旧会话（还没有「接收端歇着」这个做法时真机上是这样）：
  // 这一段说「正在重新连接车机」、转圈，不说「连接中断」（= CastPresentation.isRejoiningCarAfterWiFi）
  await load('preset=wifi-rejoin-car&speed=0');
  const rejoiningCar = await bText();
  check(rejoiningCar.includes('正在重新连接车机') && !rejoiningCar.includes('连接中断') && rejoiningCar.includes('停止投屏'),
    '重新连过 Wi‑Fi、还没出过画面时车机在重连：说「正在重新连接车机」，不说「连接中断」', rejoiningCar.slice(0, 160));
  await page.eval(`live.advance(8000); live.emit();`);
  await sleep(300);
  check((await bText()).includes('正在投屏'), '车机放手之后连回来：出画面', (await bText()).slice(0, 160));
  // 屏幕 DPI：每台接收端一项，默认「自动」带出算出的数；常用值只列这块屏填得了的、和自动一样的
  // 不重复；其他：直接填整数，填不了的当场说能填的范围、「使用」按不了；没投过的先按 50–600 收；存着的数这块屏用不了时那一行说已按
  // 自动；界面上不说缩不缩、不说毫米和倍图；设置里没有全局一条
  const dpiCardHidden = () => page.eval(`document.querySelector('#dpi-card').hidden`);
  const dpiChoices = () => page.eval(`[...document.querySelectorAll('#ios [data-act="pick-dpi"]')].map((b) => b.dataset.id).join(' ')`);
  const typeDPI = async (text) => {
    await page.eval(`(() => { const f = document.querySelector('#ios [data-dpi]'); f.value = ${JSON.stringify(text)}; f.dispatchEvent(new Event('input', { bubbles: true })); })()`);
    await sleep(150);
    return page.eval(`[document.querySelector('#ios [data-act="use-dpi"]').disabled, document.querySelector('#ios [data-dpi-problem]').textContent, getComputedStyle(document.querySelector('#ios [data-dpi-problem]')).display]`);
  };
  await load('preset=dpi-car&speed=0');
  check((await bText()).includes('屏幕 DPI') && (await bText()).includes('自动（135，屏宽 358 毫米）') && (await dpiCardHidden()) === false,
    '屏幕 DPI · 我的车（1904×672）详情：「自动（135，屏宽 358 毫米）」；右边出说明卡片', (await bText()).slice(0, 300));
  await page.eval(`(() => { live.store.dpi = { 'easyconn.reverse|HU-0001': 60 }; live.emit(); })()`);
  await sleep(300);
  check(/屏幕 DPI\s*60/.test(await bText()) && (await bText()).includes('填写的 DPI 不适用于此屏幕，已改用自动。'),
    '没投过时填的 60 在这块屏上用不了：那一行写 60，下面说已按自动', (await bText()).slice(0, 300));
  await load('preset=dpi-car-picker&speed=0');
  const dpiCar = await bText();
  check(['自动', '135（屏宽 358 毫米）', '屏宽 302 毫米', '其他', 'DPI 越低，图标越小，一屏显示的内容越多；具体显示效果由手机决定。'].every((t) => dpiCar.includes(t)) && (await dpiChoices()) === 'auto 160 202 240'
    && !/倍图|缩放|缩小|糊/.test(dpiCar),
    '屏幕 DPI 页：自动（135）、常用值 160 / 202 / 240（135 不重复列）各带屏宽、其他；不说缩不缩', `${await dpiChoices()} | ${dpiCar.slice(0, 300)}`);
  const [tooLowDisabled, tooLowText] = await typeDPI('90');
  check(tooLowDisabled === true && tooLowText === '此屏幕的可用范围为 97 至 600', '填 90（换成毫米超过 500）：「使用」按不了，当场说这块屏能填的范围（上限封在 600）', tooLowText);
  const [okDisabled, , okDisplay] = await typeDPI('150');
  check(okDisabled === false && okDisplay === 'none', '填 150：能用，不再提范围', String(okDisplay));
  await click(`#ios [data-act="use-dpi"]`, '使用 150');
  check((await page.eval(`live.ui.castStack.at(-1)`)) === 'session' && (await page.eval(`live.store.dpi['easyconn.reverse|HU-0001']`)) === 150
    && /屏幕 DPI\s*150（屏宽 322 毫米）/.test(await bText()), '用了回到详情，那一台记成 150，详情那一行写「150（屏宽 322 毫米）」', (await bText()).slice(0, 200));
  await click(`#ios [data-act="open-size"]`, '再点进去');
  check((await dpiChoices()) === 'auto 150 160 202 240', '指定过的 150 列在常用值里、打勾', await dpiChoices());
  await click(`#ios [data-act="pick-dpi"][data-id="auto"]`, '选回「自动」');
  check((await page.eval(`live.store.dpi['easyconn.reverse|HU-0001']`)) === undefined && (await bText()).includes('自动（135，屏宽 358 毫米）'), '选回自动就是不记，详情又写「自动（135，屏宽 358 毫米）」', (await bText()).slice(0, 200));
  // 设置「画面」里没有「屏幕 DPI」那一行（屏幕 DPI 按车机各存各的，只在每台车机的详情里）；那一组只剩帧率上限、分辨率上限
  await load('preset=preview-home&speed=0');
  await click(`#ios [data-act="tab"][data-id="settings"]`, '「设置」');
  const videoRows = await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content .video-setting-group .row .t')].map((t) => t.innerText.trim()))`);
  check(videoRows === JSON.stringify(['帧率上限', '分辨率上限']) && (await page.eval(`document.querySelectorAll('#ios .content [data-act="open-size"]').length`)) === 0 && !(await bText()).includes('屏幕 DPI'),
    '设置「画面」里没有「屏幕 DPI」那一行：只有帧率上限、分辨率上限（屏幕 DPI 在各台车机的详情里）', videoRows);
  await load('preset=dpi-car-new&speed=0');
  const dpiNew = await bText();
  check(dpiNew.includes('首次投屏后显示') && (await dpiChoices()) === 'auto 135 160 202 240' && dpiNew.includes('其他'),
    '没投过的车机：自动后面说首次投屏后显示，常用值全列，也能直接填', `${await dpiChoices()} | ${dpiNew.slice(0, 200)}`);
  const [unknownDisabled, unknownText] = await typeDPI('700');
  const [unknownOkDisabled] = await typeDPI('60');
  check(unknownDisabled === true && unknownText === '可用范围为 50 至 600' && unknownOkDisabled === false, '像素不知道时先按 50–600 收：700 不行（不说「这块屏」），60 可以', unknownText);
  await load('preset=dpi-browser&speed=0');
  check((await bText()).includes('202') && (await dpiChoices()) === 'auto 135 160 240',
    '车机浏览器（1920×1080）：自动（202），常用值里不再重复 202', `${await dpiChoices()} | ${(await bText()).slice(0, 200)}`);
  await load('preset=settings&speed=0');
  check(!(await bText()).includes('界面大小') && (await page.eval(`document.querySelectorAll('#ios .content [data-act="open-size"]').length`)) === 0 && (await dpiCardHidden()) === true,
    '设置里没有全局的「界面大小」，也没有「屏幕 DPI」那一行；别的场景不出说明卡片', (await bText()).slice(0, 300));
  await load('preset=list&speed=0');
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '没投过的那台车进详情');
  check((await bText()).includes('屏幕 DPI') && (await bText()).includes('自动'), '没投过的车机也有「屏幕 DPI · 自动」这一行', (await bText()).slice(0, 200));
  // 帧率上限只有设置里全局的那一条，所有车机都按它：车机那一页（详情「车载界面」那一组）没有「帧率上限」那一行、没有它点进去的
  // 那一页、没有「改为 30 帧/秒」的按钮、没有跟不上时的那句说明——那一组只有车机热点、屏幕 DPI 两行
  const carGroup = () => page.eval(`(() => {
    const g = [...document.querySelectorAll('#ios .content section.group')].find((x) => x.querySelector('.gh')?.innerText.trim() === '车载界面');
    return g ? { rows: [...g.querySelectorAll('.row .t')].map((t) => t.innerText.trim()), buttons: g.querySelectorAll('.btn-row').length, footer: g.querySelector('.gf')?.innerText ?? '',
      page: document.querySelector('#ios').innerText, fpsActs: document.querySelectorAll('#ios [data-act*="car-fps"]').length } : null;
  })()`);
  await load('preset=fps-car&speed=0');
  let carShown = await carGroup();
  check(!!carShown && eq(carShown.rows, ['车机热点', '屏幕 DPI']) && carShown.buttons === 0 && carShown.fpsActs === 0 && carShown.footer === ''
    && !/帧率上限|跟随设置|无法达到|改为 30|下次投屏时使用/.test(carShown.page) && carShown.page.includes('60 帧/秒'),
    '车机那一页没有「帧率上限」：投着我的车（60 帧）看详情，「车载界面」那一组只有车机热点、屏幕 DPI 两行，没有那一行、那个按钮、那两句说明', JSON.stringify(carShown));
  // 以前给这一台单独存过的上限不管事：存档里留着一个 30、设置里是 60，再投这一台还是按 60 谈；绕过界面直接去配也没有那个动作
  const stale = await page.eval(`(() => {
    const key = 'easyconn.reverse|HU-0001', zh = copyOf('zh'), car = () => live.snap.receivers.rows.find((r) => r.peer.identity === 'HU-0001');
    live.store.carFps = { [key]: 30 }; live.store.behind = { [key]: 60 };
    live.stopCasting(); live.cast(car()); live.advance(3000);
    const first = live.snap.session?.phase?.format?.fps ?? null;
    live.act('pick-car-fps', { id: '30' }, zh); live.act('lower-car-fps', { id: key }, zh); live.act('open-car-fps', { id: key }, zh);
    live.stopCasting(); live.cast(car()); live.advance(3000); live.emit();
    return { first, second: live.snap.session?.phase?.format?.fps ?? null, setting: live.snap.settings.maxFrameRate, stack: live.ui.castStack.join('/') };
  })()`);
  await sleep(300);
  carShown = await carGroup();
  check(eq(stale, { first: 60, second: 60, setting: 60, stack: 'session' }) && !!carShown && eq(carShown.rows, ['车机热点', '屏幕 DPI']) && carShown.footer === '' && !/无法达到|下次投屏时使用/.test(carShown.page),
    '以前给这一台单独存过的帧率上限不管事：存档里留着 30、设置里 60，再投还是按 60；按车机配帧率的那几个动作也没有了，那一页照旧', JSON.stringify([stale, carShown?.rows, carShown?.footer]));
  await page.eval(`(() => { live.stopCasting(); live.updateSettings({ ...live.snap.settings, maxFrameRate: 30 }); live.cast(live.snap.receivers.rows.find((r) => r.peer.identity === 'HU-0001')); live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  check((await page.eval(`live.snap.session?.phase?.format?.fps ?? null`)) === 30 && !/帧率上限/.test((await carGroup())?.page ?? '帧率上限'),
    '设置里改成 30：下一次投这一台就按 30（所有车机都按设置里的那一条）', String(await page.eval(`live.snap.session?.phase?.format?.fps ?? null`)));
  // 设置 ›「画面」里的帧率上限是就地弹出来选的（= Picker 的 .menu 样式）：行右边是现在的值和上下两个小箭头，没有「>」；点一下
  // 在这一行跟前弹出几档，现在的那一档打勾，不另进一页；选一档当场记下、菜单收起；点菜单外面只收起
  const fpsMenu = () => page.eval(`(() => {
    const ios = document.querySelector('#ios').getBoundingClientRect(), r = document.querySelector('#ios .content .menu-row[data-id="fps"]'), m = document.querySelector('#ios .popmenu');
    const box = (e) => { const b = e.getBoundingClientRect(); return { top: b.top - ios.top, bottom: b.bottom - ios.top, left: b.left - ios.left, right: b.right - ios.left }; };
    return { act: r?.dataset.act ?? null, value: r?.querySelector('.trail')?.innerText.trim() ?? null, chevron: !!r?.querySelector('.chev'), updown: !!r?.querySelector('.updown'),
      row: r ? box(r) : null, screen: { width: ios.width, height: ios.height }, stack: live.ui.settingsStack.join('/'), setting: live.snap.settings.maxFrameRate,
      menu: m ? { items: [...m.querySelectorAll('.mi')].map((i) => i.innerText.trim()), checked: [...m.querySelectorAll('.mi[aria-checked="true"]')].map((i) => i.innerText.trim()),
        marks: [...m.querySelectorAll('.mi')].map((i) => !!i.querySelector('.mk svg')), box: box(m) } : null };
  })()`);
  await load('preset=settings&speed=0');
  let menu = await fpsMenu();
  check(eq([menu.act, menu.value, menu.chevron, menu.updown, menu.menu, menu.setting], ['open-menu', '60 帧/秒', false, true, null, 60]),
    '设置里的帧率上限：默认 60，行右边是「60 帧/秒」和上下两个小箭头、没有「>」，没点时不弹', JSON.stringify(menu));
  await click(`#ios .content .menu-row[data-id="fps"]`, '设置里的「帧率上限」');
  menu = await fpsMenu();
  check(!!menu.menu && eq(menu.menu.items, ['30 帧/秒', '60 帧/秒']) && eq(menu.menu.checked, ['60 帧/秒']) && eq(menu.menu.marks, [false, true]) && menu.stack === ''
    && (await page.eval(`document.querySelector('#ios .content')?.dataset.route`)) === 'settings:root',
    '点「帧率上限」：就地弹出 30 / 60 两档，现在的 60 打勾；人还在设置页，没有另进一页', JSON.stringify(menu));
  check(!!menu.menu && menu.menu.box.top >= menu.row.bottom - 1 && menu.menu.box.top <= menu.row.bottom + 12 && Math.abs(menu.menu.box.right - (menu.row.right - 12)) <= 2
    && menu.menu.box.left >= 8 && menu.menu.box.bottom <= menu.screen.height - 8,
    '弹出来的菜单贴在那一行下面、靠右，整个在屏里', JSON.stringify([menu.row, menu.menu?.box, menu.screen]));
  await click(`#ios .popmenu .mi[data-id="30"]`, '菜单里的「30 帧/秒」');
  menu = await fpsMenu();
  check(eq([menu.value, menu.menu, menu.setting, menu.stack], ['30 帧/秒', null, 30, '']), '选了 30：菜单收起，那一行写「30 帧/秒」，设置里记下 30，人还在设置页', JSON.stringify(menu));
  await click(`#ios .content .menu-row[data-id="fps"]`, '再点「帧率上限」');
  menu = await fpsMenu();
  const reopened = menu.menu?.checked ?? null;
  await click(`#ios .menu-back`, '菜单外面');
  menu = await fpsMenu();
  check(eq(reopened, ['30 帧/秒']) && eq([menu.value, menu.menu, menu.setting], ['30 帧/秒', null, 30]), '再点开：打勾的是 30；点菜单外面只收起，不改', JSON.stringify([reopened, menu]));
  await page.eval(`(() => { live.updateSettings({ ...live.snap.settings, maxFrameRate: 50 }); live.emit(); return 1; })()`);
  await sleep(300);
  await click(`#ios .content .menu-row[data-id="fps"]`, '存着 50 时点「帧率上限」');
  menu = await fpsMenu();
  check(eq(menu.menu?.items, ['30 帧/秒', '50 帧/秒', '60 帧/秒']) && eq(menu.menu?.checked, ['50 帧/秒']), '存着的值不在那两档里（50）：也列出来、打勾', JSON.stringify(menu.menu));
  for (const [orient, what] of [['portrait', '竖放'], ['landscape', '横放']]) {
    await load(`preset=fps-menu&speed=0&orient=${orient}`);
    menu = await fpsMenu();
    check(!!menu.menu && eq(menu.menu.checked, ['60 帧/秒']) && menu.menu.box.top >= 8 && menu.menu.box.bottom <= menu.screen.height - 8 && menu.menu.box.left >= 8 && menu.menu.box.right <= menu.screen.width - 8,
      `场景「设置 · 帧率上限的下拉」（${what}）：菜单开着，整个在屏里`, JSON.stringify([menu.menu?.box, menu.screen]));
  }
  // 框的比例在头一次知道画面多大时定住（= CastPreview.isGuess + CastPreviewView.freeze）。头一回投这台车机、还没记过像素：
  // 连接中先按 16:9 摆着、不定；出了画面照车机的比例定住（只挪这一次），之后格式再变也不动。原来在开投那一刻就按 16:9 定住，
  // 头一回投的那一整遍框都是 16:9、车机的宽画面在里面上下留黑边（模拟器截图上看到的就是这一种）
  const cardBox = () => page.eval(`(() => { const p = document.querySelector('#ios .cast-card .preview'); if (!p) return null; const r = p.getBoundingClientRect(); return { ratio: r.width / r.height, inCard: true }; })()`);
  await load('preset=preview-first-cast&speed=0');
  const guessedBox = await cardBox();
  check(!!guessedBox && Math.abs(guessedBox.ratio - 16 / 9) < 0.05 && guessedBox.inCard, '头一回投这台车机、连接中：还不知道画面多大，框先按 16:9 摆着', JSON.stringify(guessedBox));
  await page.eval(`(() => { live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  const knownBox = await cardBox();
  check(!!knownBox && Math.abs(knownBox.ratio - 1904 / 672) < 0.05, '出了画面：框照车机画面的比例定住（1904 × 672）', JSON.stringify(knownBox));
  await page.eval(`(() => { const f = live.snap.session?.phase.format; if (f) { f.width = 1280; f.height = 720; } live.emit(); return 1; })()`);
  await sleep(300);
  const keptBox = await cardBox();
  check(!!keptBox && Math.abs(keptBox.ratio - 1904 / 672) < 0.05, '定住之后谈成的格式再变，框不动（画面按自己的比例放在框里）', JSON.stringify(keptBox));
  // 投过一回、记着像素了：再投时从连接中起就是车机的比例，不用等
  await page.eval(`(() => { live.stopCasting(); live.advance(500); const r = live.snap.receivers.rows.find((x) => x.peer.identity === 'HU-0001'); live.cast(r); live.advance(200); live.emit(); return 1; })()`);
  await sleep(300);
  const rememberedBox = await cardBox();
  check(!!rememberedBox && (await page.eval(`live.snap.session?.phase.kind`)) !== 'streaming' && Math.abs(rememberedBox.ratio - 1904 / 672) < 0.05,
    '这台车机投过一回之后：再投时还在连接中，框就已经是车机的比例', JSON.stringify([rememberedBox, await page.eval(`live.snap.session?.phase.kind`)]));
  // 记着的像素和这一次谈成的不一样（车机换了分辨率）：框照开投那一刻记着的定住，出了画面也不改（「不跳」）
  await page.eval(`(() => { live.stopCasting(); live.advance(500); live.store.formats['easyconn.reverse|HU-0001'] = [1280, 720]; const r = live.snap.receivers.rows.find((x) => x.peer.identity === 'HU-0001'); live.cast(r); live.advance(200); live.emit(); return 1; })()`);
  await sleep(300);
  const staleBox = await cardBox();
  await page.eval(`(() => { live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  const staleKept = await cardBox(), staleFormat = await page.eval(`(() => { const f = live.snap.session?.phase.format; return f ? [f.width, f.height] : null; })()`);
  check(!!staleBox && !!staleKept && Math.abs(staleBox.ratio - 1280 / 720) < 0.05 && Math.abs(staleKept.ratio - 1280 / 720) < 0.05 && eq(staleFormat, [1904, 672]),
    '记着的像素和这一次谈成的不一样：框从连接中起照记着的定住，出了画面不改', JSON.stringify([staleBox, staleKept, staleFormat]));
  // 投屏画面预览：首页正在投的那一台的卡里出画面，按画面比例摆；还没出画面时一句；设置里能关。
  // 卡里从上到下：车机名、预览、三行、「停止投屏」（定下来的排法 A；次序和不跳在下面「合成一张卡」那几项里验）
  const previewBox = () => page.eval(`(() => {
    const p = document.querySelector('#ios .preview'); if (!p) return null;
    const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const r = p.getBoundingClientRect(), before = p.closest('section').previousElementSibling, card = p.closest('.cast-card'), wrap = p.closest('.preview-wrap');
    const list = card?.querySelector('.list')?.getBoundingClientRect(), w = wrap?.getBoundingClientRect();
    return { ratio: Math.round((r.width / r.height) * 100) / 100, label: p.getAttribute('aria-label'), hint: p.getAttribute('aria-description'), afterStop: !!before?.querySelector('[data-act="stop"]'),
      text: p.innerText.trim(), picture: !!p.querySelector('.cp'), placeholder: p.classList.contains('placeholder'), play: !!p.querySelector('.preview-play'),
      inCard: !!card, height: Math.round(r.height / s), says: p.querySelector('.preview-hint')?.innerText.trim() ?? null,
      // 嵌在卡里：左右各留多少、圆角多大
      inset: list && w ? [Math.round((w.left - list.left) / s), Math.round((list.right - w.right) / s)] : null, radius: wrap ? getComputedStyle(wrap).borderTopLeftRadius : null };
  })()`);
  // 默认不显示：灰色无边框的占位，中间一个播放图标，不解码；点中间显示，再点暂停停在最后一帧，再点又显示
  await load('preset=preview-home&speed=0');
  const shownPreview = await previewBox();
  check(!!shownPreview && Math.abs(shownPreview.ratio - 1904 / 672) < 0.05 && shownPreview.inCard && shownPreview.placeholder && shownPreview.play && !shownPreview.picture
    && shownPreview.label === '轻点显示投屏画面', '首页投着：卡里是灰色占位，默认不显示画面；框是车机画面的比例', JSON.stringify(shownPreview));
  check(!!shownPreview && eq(shownPreview.inset, [14, 14]) && shownPreview.radius === '12px' && shownPreview.says === '轻点显示投屏画面',
    '预览嵌在卡里：左右各留 14、圆角 12；占位上播放标记下面一句「轻点显示投屏画面」（和旁白念的同一句）', JSON.stringify(shownPreview));
  await click(`#ios .preview`, '点中间');
  let tapped = await previewBox();
  check(!!tapped && tapped.picture && !tapped.placeholder && !tapped.play && tapped.says === null && tapped.label === '投屏画面' && tapped.hint === '轻点暂停'
    && tapped.height === shownPreview.height && eq(tapped.inset, [14, 14]), '点了：显示同一画面（旁白提示轻点暂停）；那一句只在占位上有；框的大小不变', JSON.stringify(tapped));
  await click(`#ios .preview`, '再点');
  tapped = await previewBox();
  check(!!tapped && tapped.picture && tapped.play && tapped.label === '投屏画面，已暂停' && tapped.hint === '轻点继续播放', '再点：暂停，停在最后一帧，中间一个播放图标', JSON.stringify(tapped));
  await click(`#ios .preview`, '再点一次');
  tapped = await previewBox();
  check(!!tapped && tapped.picture && !tapped.play && tapped.label === '投屏画面', '再点：又显示', JSON.stringify(tapped));
  // 出过画面，这台的像素就记下了：停了再投，卡里的框从点开始那一下起就是 1904×672 的比例
  await click(`#ios .cast-card .home-action[data-act="stop"]`, '停止投屏');
  await click(`#ios .content .home-action[data-act="cast-pick"]`, '再开始投屏');
  const remembered = await previewBox();
  check(!!remembered && remembered.placeholder && Math.abs(remembered.ratio - 1904 / 672) < 0.05 && eq(remembered.inset, [14, 14]),
    '这台投过、记着像素：再投时卡里的框按 1904×672 的比例摆', JSON.stringify(remembered));
  // 竖放时点「开始投屏」那一下卡展开，按钮原来的位置换成了预览的占位：紧跟着点到的那一下不当真（连点不把预览点播起来），
  // 过了一秒照常（= CastViewModel.ignoresPreviewTap，和紧跟着点到的「停止投屏」同一条规矩）
  const strayTap = await page.eval(`(() => {
    const zh = copyOf('zh'), p = new Proto({}); p.applyPreset('list');
    const row = p.snap.receivers.rows.find((r) => r.peer.sinkID === 'easyconn.reverse');
    p.act('cast-pick', { id: row.id }, zh); p.advance(700); p.act('preview-tap', {}, zh);
    const right = p.ui.previewMode ?? 'placeholder';
    p.advance(400); p.act('preview-tap', {}, zh);
    return { casting: !!p.snap.session, right, later: p.ui.previewMode ?? 'placeholder' };
  })()`);
  check(strayTap.casting && strayTap.right === 'placeholder' && strayTap.later === 'live',
    '点了「开始投屏」紧跟着又点到预览（连点）：这一下不当真，预览还是占位；过了一秒再点照常播', JSON.stringify(strayTap));
  await load('preset=preview-waiting&speed=0');
  check((await previewBox())?.text === '正在接收画面', '点开了、画面还没到：黑底一句「正在接收画面」', JSON.stringify(await previewBox()));
  await load('preset=preview-connecting&speed=0');
  check((await previewBox())?.placeholder === true, '还在连接：那一块已经在，是占位（为换尺寸重来时不收起）', JSON.stringify(await previewBox()));
  // 投着的时候，预览下面固定三行实时数（口子）：拿不到的写「—」不写 0；不叫丢包、不叫延迟
  const liveStats = () => page.eval(`(() => {
    const d = document.querySelector('#ios .stats'); if (!d) return null;
    const v = (k) => d.querySelector('[data-stat="' + k + '"]')?.innerText.trim();
    const sec = d.closest('section');
    // 值里带颜色层次的那几段：['tone-good:有声'] 这样；toned 的颜色要真的和这一行平常的字不一样。每一段外面还有一层不许断行的
    // 壳（.part），不算在里面
    const tones = (k) => [...d.querySelectorAll('[data-stat="' + k + '"] span[class^="tone-"]')].map((x) => x.className + ':' + x.innerText.trim());
    const differs = (k) => [...d.querySelectorAll('[data-stat="' + k + '"] span[class^="tone-"]')].every((x) => getComputedStyle(x).color !== getComputedStyle(x.parentElement).color);
    return { video: v('video'), transport: v('transport'), audio: v('audio'), titles: [...d.querySelectorAll('dt')].map((x) => x.innerText.trim()),
      tones: { video: tones('video'), transport: tones('transport'), audio: tones('audio') }, tonedDiffer: differs('transport') && differs('audio'),
      // 紧挨在预览下面：卡里是同一组里预览的下一项，不合卡的排法里是预览那一组的下一组
      afterPreview: d.previousElementSibling?.matches('.preview-wrap') || !!sec.previousElementSibling?.querySelector('.preview'),
      lineAbove: parseFloat(getComputedStyle(d).borderTopWidth) > 0, footer: sec.querySelector('.gf')?.innerText.trim() ?? '' };
  })()`);
  await load('preset=preview-home&speed=0');
  let stats = await liveStats();
  check(!!stats && stats.titles.join('/') === '画面/传输/声音' && stats.afterPreview && stats.lineAbove && /^[\d.]+ Mbps · \d+ 帧\/秒$/.test(stats.video)
    && /^已发送 [\d,]+ 帧 · 丢帧 0 · 积压 \d+ 毫秒$/.test(stats.transport) && stats.audio === '48 kHz · 有声' && stats.footer === '',
    '投着：预览下面（隔一条线）固定三行（画面 / 传输 / 声音）——码率、实际帧率（尺寸状态行已有），已发、丢、积压，声音；只有一路时不写「第一路」；解释不在首页', JSON.stringify(stats));
  check(!!stats && stats.tones.audio.join('|') === 'tone-good:有声' && stats.tones.transport.length === 0 && stats.tones.video.length === 0 && stats.tonedDiffer,
    '颜色层次：只有「有声」那一段是绿的；丢帧 0、不高的积压、画面那一行都是平常的字', JSON.stringify(stats));
  check(!/丢包|延迟/.test(JSON.stringify(stats)), '不叫丢包、不叫延迟：走 TCP，看不到网络丢包', JSON.stringify(stats));
  await load('preset=preview-connecting&speed=0');
  stats = await liveStats();
  check(!!stats && stats.video === '—' && stats.transport === '—' && stats.titles.length === 3, '还在连接：三行还在，拿不到的写「—」、不写 0', JSON.stringify(stats));
  await load('preset=stats-behind&speed=0');
  stats = await liveStats();
  check(!!stats && stats.transport.includes('丢帧 85') && stats.transport.includes('积压 420 毫秒'), '车机取得慢：丢了几幅、积压多久照实写', JSON.stringify(stats));
  check(!!stats && stats.tones.transport.join('|') === 'tone-warning:丢帧 85|tone-warning:积压 420 毫秒' && stats.tonedDiffer,
    '丢帧大于 0：那一段标成要留意的（橙）；积压 420 毫秒到了清队线（500 毫秒）的一半，也标', JSON.stringify(stats));
  // 积压的线是接收端自己的清队门槛（= SinkLiveStats.backlogClearsAt），到一半才标：249 不标、250 标；没有这条线的不标
  const backlogTone = await page.eval(`(() => {
    const zh = copyOf('zh'), p = new Proto({}); p.applyPreset('stats-behind');
    const toned = (ms) => { p.world.statsBacklogMs = ms; return /tone-warning">积压/.test(liveStatsB(p, zh, homeRowsB(p, zh, 'zh').rows[0])); };
    const out = { at249: toned(249), at250: toned(250), at0: toned(0) };
    const stats = p.liveStats; p.liveStats = () => { const s = stats.call(p); s.transport.backlogClearsAtMs = null; return s; };
    out.noLine = toned(480);
    return out;
  })()`);
  check(eq(backlogTone, { at249: false, at250: true, at0: false, noLine: false }), '积压不到清队线的一半不标，到了才标；接收端没给线的不标（界面里不另编一个数）', JSON.stringify(backlogTone));
  await load('preset=stats-mic&speed=0');
  stats = await liveStats();
  check(!!stats && stats.audio.endsWith('麦克风 16 kHz'), '开了麦克风的调试参数：声音那一行带上麦克风', JSON.stringify(stats));
  // 车机在握手里明说它没有麦克风（= LiveStatsLines）：不请它录，声音那一行末尾说「车机报告无麦克风」
  await load('preset=stats-mic-none&speed=0');
  stats = await liveStats();
  check(!!stats && stats.audio.endsWith('· 车机报告无麦克风') && !stats.audio.includes('麦克风 16 kHz'), '车机报告没有麦克风：声音那一行末尾说这一句，不写采样率', JSON.stringify(stats));
  await load('preset=stats-mic-none&lang=en&speed=0');
  stats = await liveStats();
  check(!!stats && stats.audio.endsWith('car reports no mic'), '英文那一句', JSON.stringify(stats));
  // 首页正在投的那一台合成一张卡：A 停止在卡底，B 停止紧跟车机名；点开始那一下卡就是完整的样子，
  // 之后到投屏结束每一项的位置和大小都不变（第一幅画面到了也不推）；状态行不写帧率；三行下面那段解释挪到详情
  const cardLayout = () => page.eval(`(() => {
    const card = document.querySelectorAll('#ios .cast-card');
    if (card.length !== 1) return { cards: card.length };
    const box = (sel) => { const el = card[0].querySelector(sel); if (!el) return null; const r = el.getBoundingClientRect(); return [Math.round(r.top), Math.round(r.height)]; };
    return { cards: 1, status: box('.home-row'), preview: box('.preview'), stats: box('.stats'), button: box('.home-action'),
      statusText: card[0].querySelector('.home-row').innerText, footer: card[0].querySelector('.gf')?.innerText ?? '' };
  })()`);
  for (const layout of ['a', 'b']) {
    const seen = [];
    for (const preset of ['preview-connecting', 'preview-home', 'preview-live']) {
      await load(`preset=${preset}&speed=0&card=${layout}`);
      seen.push(await cardLayout());
    }
    const [connecting, idle, playing] = seen;
    const order = layout === 'a' ? ['status', 'preview', 'stats', 'button'] : ['status', 'button', 'preview', 'stats'];
    const ordered = order.every((k, i) => i === 0 || (connecting[k] && connecting[order[i - 1]] && connecting[k][0] > connecting[order[i - 1]][0]));
    check(connecting.cards === 1 && ordered, `卡 ${layout.toUpperCase()}：一张卡，从上到下 ${order.join(' / ')}`, JSON.stringify(connecting));
    const same = (a, b) => ['status', 'preview', 'stats', 'button'].every((k) => JSON.stringify(a[k]) === JSON.stringify(b[k]));
    check(same(connecting, idle) && same(idle, playing), `卡 ${layout.toUpperCase()}：正在连、在投、在播三个样子里每一项的位置和大小都一样（不跳；投过的车，头一回投的那一种在上面「框先不定住」里）`, JSON.stringify([connecting, idle, playing].map(({ statusText, ...r }) => r)));
    check(!idle.statusText.includes('帧/秒') && idle.statusText.includes('1904 × 672') && !idle.footer.includes('每秒更新'),
      `卡 ${layout.toUpperCase()}：状态行不写帧率（下面有实际帧率）、三行下面那段解释不在首页`, JSON.stringify(idle));
  }
  // 定下来的是 A（= HomeView.castCardLayout == .buttonLast）：不带 card 参数就是它；原来不合卡的三块还看得到（card=off）
  await load('preset=preview-home&speed=0');
  const cardDefault = await cardLayout();
  await load('preset=preview-home&speed=0&card=a');
  check(cardDefault.cards === 1 && eq(cardDefault, await cardLayout()) && cardDefault.button[0] > cardDefault.stats[0], '默认就是定下来的那张卡（A）：「停止投屏」在卡的最底下', JSON.stringify(cardDefault));
  await load('preset=preview-home&speed=0&card=off');
  const cardOff = await page.eval(`[...document.querySelectorAll('#ios .content section.group')].map((g) => [!!g.querySelector('[data-act="stop"]'), !!g.querySelector('.preview'), !!g.querySelector('.stats'), !!g.querySelector('.gf')])`);
  check((await cardLayout()).cards === 0 && eq(cardOff.slice(0, 3), [[true, false, false, false], [false, true, false, false], [false, false, true, true]]),
    '原来不合卡的排法（card=off）还在：车机名 + 停止一组、预览一组、三行一组带页脚', JSON.stringify(cardOff));
  // 辅助字号下预览压矮（= CastPreviewView.isCompact）：框通栏、定高 84，三种样子里都一样高；画面照自己的比例放在框里
  await load('preset=preview-home&speed=0&dt=1.9');
  const compact = [await previewBox()];
  await click(`#ios .preview`, '点中间');
  compact.push(await previewBox());
  const compactFit = await page.eval(`(() => { const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const b = document.querySelector('#ios .preview').getBoundingClientRect(), f = document.querySelector('#ios .preview .cp-fit').getBoundingClientRect();
    return { box: [Math.round(b.width / s), Math.round(b.height / s)], picture: [Math.round(f.width / s), Math.round(f.height / s)], centered: Math.abs((f.left + f.right) / 2 - (b.left + b.right) / 2) < 1.5 }; })()`);
  await click(`#ios .preview`, '再点');
  compact.push(await previewBox());
  check(compact.every((c) => c && c.height === 84 && eq(c.inset, [14, 14])) && compact[0].says === '轻点显示投屏画面',
    '特大字号：卡里的预览压矮到 84、通栏，占位、在播、暂停三种样子一样高（字放大了「停止投屏」不被挤出首屏）', JSON.stringify(compact));
  check(compactFit.picture[1] === 84 && Math.abs(compactFit.picture[0] / compactFit.picture[1] - 1904 / 672) < 0.05 && compactFit.picture[0] < compactFit.box[0] && compactFit.centered,
    '压矮的框里画面照自己的比例放、居中，两边留黑边，不拉伸', JSON.stringify(compactFit));
  await load('preset=preview-home&speed=0');
  await click(`#ios .cast-card .home-row`, '点卡上的车机那一行进详情');
  await click(`#ios [data-act="open-diagnostics"]`, '「连接诊断」');
  check((await bText()).includes('每秒更新。「丢帧」为未送达车机的帧数'), '三行下面那段解释在详情的「连接诊断」里（读数那一组下面）', (await bText()).slice(0, 200));
  await load('preset=preview-off&speed=0');
  check((await previewBox()) === null, '设置里关掉：首页没有画面');
  check((await liveStats()) !== null, '预览关了：三行实时数照样在');
  await load('preset=list&speed=0');
  check((await previewBox()) === null, '没在投：没有画面');
  check((await liveStats()) === null, '没在投：没有实时数');
  await load('preset=settings&speed=0');
  check((await bText()).includes('首页显示投屏画面') && (await bText()).includes('轻点可显示或暂停画面') && (await bText()).includes('车机画面会短暂模糊') && !(await bText()).includes('只能看、不能点'),
    '设置里有「首页显示投屏画面」开关和说明（点按显示、再点暂停、点开时车机会短暂发虚）', (await bText()).slice(0, 300));
  await click(`#ios [data-act="toggle-preview"]`, '关掉预览');
  check((await page.eval(`live.snap.settings.showsPreview`)) === false, '关了记成不显示');
  // ---------- 手机在不在车机的网络上、新的连接流程（App 现在的做法；原型里 net-* 预设走它） ----------
  // 实车上状态栏是 5G、没有 Wi‑Fi 图标，容易以为手机没连车机热点；记录里那几遍手机其实已经在车机的网段上。车机的地址落在手机 Wi‑Fi（en0）
  // 的网段里就是「在」，不读 Wi‑Fi 名。首页没在投的那一行说在；详情里一行说在不在；一台都没找到时手机连没连着 Wi‑Fi 分开说
  const netRow = () => page.eval(`(() => { const r = document.querySelector('#ios .home-row'); if (!r) return null; const s = r.querySelector('.s');
    return { text: s?.innerText.trim() ?? null, glyph: !!s?.querySelector('.net-glyph svg'), cut: s ? s.scrollWidth > s.clientWidth + 1 : null,
      button: document.querySelector('#ios .home-action')?.innerText.trim() ?? null, bar: document.querySelector('#ios .sb .r')?.innerText.trim() ?? null,
      barWiFi: document.querySelectorAll('#ios .sb .r svg').length }; })()`);
  const netDetail = () => page.eval(`(() => { const row = document.querySelector('#ios .net-row'); const group = row?.closest('.group');
    return { head: document.querySelector('#ios .detail-head .t')?.innerText.trim() ?? null, state: row?.dataset.net ?? null, title: row?.querySelector('.t')?.innerText.trim() ?? null,
      value: row?.querySelector('.trail')?.innerText.trim() ?? null, glyph: !!row?.querySelector('.net-glyph svg'), first: group ? group.querySelector('.row') === row : null,
      footer: group?.querySelector('.gf')?.innerText.trim() ?? '' }; })()`);
  const openFirstDetail = async () => { await page.eval(`(() => { live.ui.detailFor = live.snap.receivers.rows[0].id; live.ui.castStack = ['session']; live.emit(); return 1; })()`); await sleep(300); };
  await loadPreset('net-on');
  let net = await netRow();
  check(net?.text === '手机已连接车机热点' && net.glyph === true && net.cut === false && net.button === '开始投屏',
    '手机在车机的网络上、没在投：那一行写「手机已连接车机热点」，前面一个 Wi‑Fi 图标，一行放得下；按钮照旧「开始投屏」', JSON.stringify(net));
  check(net?.bar === '5G' && net.barWiFi === 2, '原型的状态栏照真机上的样子：连着车机热点时是「5G」，没有 Wi‑Fi 图标', JSON.stringify(net));
  await openFirstDetail();
  let netIn = await netDetail();
  check(netIn.head === '未在投屏' && netIn.state === 'on' && netIn.title === '手机网络' && netIn.value === '已连接车机热点' && netIn.glyph === true && netIn.first === true
    && netIn.footer.includes('连接车机热点时，手机状态栏可能仍显示蜂窝信号、不显示 Wi‑Fi 图标，属正常现象。'),
    '详情：顶上还说投没投；「车载界面」那一组头一行「手机网络　已连接车机热点」，页脚说状态栏可能不显示 Wi‑Fi 图标', JSON.stringify(netIn));
  // 开投之后那一行说投屏的状态，不说网络；停了又说回来
  await page.eval(`(() => { live.ui.castStack = []; live.emit(); return 1; })()`);
  await sleep(200);
  await click(`#ios .content [data-act="cast-pick"]`, '「开始投屏」');
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '手机在车机的网络上：开投', timeout: 10000 }));
  net = await netRow();
  check(!!net && net.text.startsWith('正在投屏') && net.glyph === false, '投着：那一行说投屏的状态，不带网络那一句', JSON.stringify(net));
  await page.eval(`(() => { live.stopCasting(); return 1; })()`);
  await sleep(400);
  net = await netRow();
  check(net?.text === '手机已连接车机热点' && net.glyph === true, '停了：那一行说回「手机已连接车机热点」', JSON.stringify(net));
  // 手机换到别的 Wi‑Fi 上（和车机不在一个网段）：那一句撤掉，照旧说「上次连接」；状态栏画 Wi‑Fi 图标
  await page.eval(`(() => { live.world.addresses = 'other'; live.refreshLocalAddresses(); live.emit(); return 1; })()`);
  await sleep(300);
  net = await netRow();
  check(!!net && net.text !== '手机已连接车机热点' && net.glyph === false && net.bar === '' && net.barWiFi === 3,
    '手机到了别的 Wi‑Fi 上：那一行不再说连着车机热点；状态栏画 Wi‑Fi 图标', JSON.stringify(net));
  // 默认的那一种（只开着个人热点，车机不在手机 Wi‑Fi 的网段里）：照旧，不说
  await loadPreset('list');
  net = await netRow();
  check(!!net && net.text !== '手机已连接车机热点' && net.glyph === false, '说不出在车机网络上的（只开着个人热点）：那一行照旧', JSON.stringify(net));
  await openFirstDetail();
  check((await netDetail()).state === null && !(await bText()).includes('手机网络'), '只开着个人热点：详情里不画「手机网络」那一行（那一档不给它添话）', JSON.stringify(await netDetail()));
  // 没存热点的那一台：照旧「尚未设置车机热点」，不带图标
  await loadPreset('wifi-per-car');
  const netRows = await page.eval(`[...document.querySelectorAll('#ios .home-row')].map((r) => [r.querySelector('.t').innerText.trim(), r.querySelector('.s').innerText.trim(), !!r.querySelector('.net-glyph')])`);
  check(eq(netRows, [['家里的车', '尚未设置车机热点', false], ['我的车', '手机已连接车机热点', true]]), '两台都在手机的 Wi‑Fi 上：存过热点的那台说连着，没存的照旧「尚未设置车机热点」', JSON.stringify(netRows));
  // 没投成之后手机到了别的 Wi‑Fi 上：详情说没连着——只这一行（一项事实），这一组下面不叫人去系统设置里连热点
  await loadPreset('net-off');
  const netOut = await netDetail();
  check(netOut.state === 'off' && netOut.value === '未连接车机热点' && netOut.glyph === false && !netOut.footer.includes('无线局域网') && !netOut.footer.includes('连接车机热点。')
    && !netOut.footer.includes('属正常现象'), '手机不在车机的网络上：详情「手机网络　未连接车机热点」，这一组下面不叫人自己去连热点', JSON.stringify(netOut));
  // 一台都没找到、搜了一阵：手机连没连着 Wi‑Fi 分开说，各只一句
  const searchHint = async (preset) => { await loadPreset(preset); return page.eval(`document.querySelector('#ios .search-group .gf')?.innerText.trim() ?? ''`); };
  check((await searchHint('net-search-wifi')) === '手机已连接 Wi‑Fi，但未发现车机。请确认连接的是车机热点，并在车机上打开投屏应用。', '没找到车机、手机连着 Wi‑Fi：说连着、没发现，请确认连的是车机热点');
  check((await searchHint('net-search-none')) === '手机未连接 Wi‑Fi。请在手机的「设置 › 无线局域网」中连接车机热点，并在车机上打开投屏应用。', '没找到车机、手机没连 Wi‑Fi：说没连、去哪连');
  // 新的连接流程（只有 net-* 预设走）。手机在车机的网络上：只有「开始投屏」，不问热点；
  // 不在：明说，两条路——按钮（App 请系统去连；没存过热点先经蓝牙向车机要）、组下面一句（自己去系统设置里连）；表单只在蓝牙要不到之后出；
  // 上次用的那一台没找到也留着那一行
  const netGroup = () => page.eval(`(() => { const r = document.querySelector('#ios .home-row'); if (!r) return null; const g = r.closest('.group'), b = g.querySelector('.home-action');
    const all = [...g.querySelectorAll('.btn-row')];
    return { text: r.querySelector('.s')?.innerText.trim() ?? null, glyph: !!r.querySelector('.net-glyph svg'), plain: r.tagName !== 'BUTTON', car: r.dataset.car ?? null, chevron: !!r.querySelector('.chev'), button: b?.innerText.trim() ?? null, disabled: b?.disabled ?? null,
      buttons: all.map((x) => x.innerText.trim()), quiets: all.map((x) => x.classList.contains('quiet')),
      footer: g.querySelector('.gf')?.innerText.trim() ?? '', searching: document.querySelector('#ios .content').innerText.includes('正在搜索车机'), sheet: !!document.querySelector('#ios [data-act="wifi-save"]'),
      top: Math.round(r.getBoundingClientRect().top) }; })()`);
  await loadPreset('net-on-new');
  let flow = await netGroup();
  check(flow?.text === '手机已连接车机热点' && flow.button === '开始投屏' && flow.disabled === false && !(await bText()).includes('尚未设置车机热点') && !(await bText()).includes('填写热点名称和密码'),
    '新流程：没存过热点、手机已经在车机的网络上——只有「开始投屏」，不问热点', JSON.stringify(flow));
  // 详情里存着的那一份叫「热点名称和密码」，没存过写「未填写」：不和上面一行「手机网络　已连接车机热点」打架
  await openFirstDetail();
  const savedRow = await page.eval(`(() => { const r = document.querySelector('#ios .saved-wifi-row'); return r ? [r.querySelector('.t').innerText.trim(), r.querySelector('.trail').innerText.trim()] : null; })()`);
  check(eq(savedRow, ['热点名称和密码', '未填写']) && (await netDetail()).value === '已连接车机热点' && !(await bText()).includes('未设置')
    && (await netDetail()).footer.includes('手机已连接车机热点时无需填写。'),
    '新流程的详情：「手机网络　已连接车机热点」下面那一行是「热点名称和密码　未填写」，不写「车机热点　未设置」；页脚说连着时不用填', JSON.stringify([savedRow, (await netDetail()).footer]));
  await page.eval(`(() => { live.ui.castStack = []; live.emit(); return 1; })()`);
  await sleep(200);
  await soft(click(`#ios .content [data-act="cast-pick"]`, '「开始投屏」（没存过热点）'));
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '新流程：没存过热点直接开投', timeout: 10000 }));
  check((await netGroup())?.sheet === false && (await bText()).includes('正在投屏'), '点了就投，不弹热点的表单', JSON.stringify(await netGroup()));
  await loadPreset('net-away');
  flow = await netGroup();
  const awayTop = flow?.top;
  check(flow?.text === '上次连接' && flow.glyph === false && flow.button === '开始投屏' && flow.buttons.length === 1 && flow.searching === false
    && flow.footer === '' && !(await bText()).includes('热点'),
    '新流程：上次用的那一台没找到、手机不在它的网络上——那一行留着，只有名字、「上次连接」和一个「开始投屏」，整页不提热点、不叫人自己去连；不另画「正在搜索车机」', JSON.stringify(flow));
  // 关掉自动连接再点：连上之后是这一下自己接着开投的，不是靠「上次用的车机出现就自动连」
  await page.eval(`(() => { live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); live.emit(); return 1; })()`);
  await sleep(200);
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」'));
  await sleep(300);
  flow = await netGroup();
  // 请系统去连的那一段带着「已等几秒 / 最多几秒」（= CastCopy.bluetoothJoining(waited:of:)，每秒跳一下）；那一组下面说最多等多久、连上了自己开投
  const joiningLine = /^正在连接车机热点（\d+ \/ 30 秒）$/;
  const joiningNote = '手机正在连接车机热点，最长需 30 秒；连接后将自动开始投屏，请稍候无需操作。';
  check(joiningLine.test(flow?.text ?? '') && flow.button === '停止投屏' && flow.top === awayTop && flow.footer === joiningNote,
    '点了：那一行原地写「正在连接车机热点（已等几秒 / 30 秒）」，按钮换成「停止投屏」，下面一句说最长需 30 秒、连接后自动开始', JSON.stringify(flow));
  const joinBefore = flow?.text;
  await page.eval(`(() => { live.advance(1100); live.emit(); return 1; })()`);
  await sleep(200);
  const joinAfter = (await netGroup())?.text;
  check(joiningLine.test(joinAfter ?? '') && joinAfter !== joinBefore, '过了一秒那个数跟着跳（不动的话像卡住了）', JSON.stringify([joinBefore, joinAfter]));
  // 等着的时候那一组下面只说这一句：个人热点开着的那一句等它过去再说
  await page.eval(`(() => { live.world.addresses = 'both'; live.refreshLocalAddresses(); live.emit(); return 1; })()`);
  await sleep(200);
  check((await netGroup())?.footer === joiningNote, '等着的时候手机的个人热点开着：下面还是只说那一句，个人热点那一句先不说', JSON.stringify((await netGroup())?.footer));
  await page.eval(`(() => { live.world.addresses = 'other'; live.refreshLocalAddresses(); live.emit(); return 1; })()`);
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '新流程：连上车机热点、车机出现、开投', timeout: 15000 }));
  flow = await netGroup();
  check(!!flow && flow.text.startsWith('正在投屏') && flow.top === awayTop, '连上了、车机出现了就开投，还是那一行、位置没动', JSON.stringify(flow));
  // 没存过热点：和存过的看着一样，还是那一个按钮；点了 App 先经蓝牙向车机要热点，拿到记到这台车名下、接着连、连上开投
  await loadPreset('net-away-new');
  flow = await netGroup();
  check(flow?.text === '上次连接' && flow.button === '开始投屏' && flow.buttons.length === 1 && flow.footer === ''
    && !(await bText()).includes('填写热点名称和密码'),
    '新流程：不在车机的网络上、没存过热点——和存过的一样只有一个「开始投屏」，不先叫填', JSON.stringify(flow));
  await page.eval(`(() => { speed = 0; live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); live.emit(); return 1; })()`);
  await sleep(200);
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」（没存过热点）'));
  // 点的时候蓝牙里还没听到车机：头一句是「查找」，听到了才是「连接」（= BluetoothCarConnection.Step.searching）
  const bleSteps = [];
  for (const ms of [300, 1400, 1300, 1600, 2600, 2500]) {
    bleSteps.push((await netGroup())?.text ?? null);
    await page.eval(`(() => { live.advance(${ms}); live.emit(); return 1; })()`);
    await sleep(200);
  }
  const bleSeen = bleSteps.filter((x, i) => x !== bleSteps[i - 1]);
  check(eq(bleSeen.map((x) => x?.replace(/（\d+ \/ 30 秒）$/, '')).filter((x, i, all) => x !== all[i - 1]).slice(0, 4), ['正在通过蓝牙查找车机', '正在通过蓝牙连接车机', '正在获取车机热点', '正在连接车机热点'])
    && (await netGroup())?.sheet === false,
    '点了：那一行依次写「正在通过蓝牙查找车机」「正在通过蓝牙连接车机」「正在获取车机热点」「正在连接车机热点」，不弹表单', JSON.stringify(bleSteps));
  await page.eval(`(() => { speed = 1; return 1; })()`);
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '新流程：经蓝牙拿到热点、连上、开投', timeout: 15000 }));
  const learned = await page.eval(`JSON.stringify(live.store.wifis ?? {})`);
  check(learned.includes('"easyconn.reverse|HU-0001"') && learned.includes('Car-AP'), '经蓝牙拿到的热点记到了这台车名下（下次不用再要）', learned.replace(/"password":"[^"]*"/g, '"password":"…"'));
  // 蓝牙要不到（车机没答）：这时才给「填写热点名称和密码」，说蓝牙没成；「重试」是次的
  await loadPreset('net-away-ble-failed');
  flow = await netGroup();
  check(flow?.text === '未能通过蓝牙获取车机热点' && eq(flow.buttons, ['填写热点名称和密码', '重试']) && eq(flow.quiets, [false, true]) && flow.sheet === false
    && flow.footer === '也可在手机的「设置 › 无线局域网」中连接车机热点，连接后即可直接投屏。',
    '新流程：蓝牙要不到——那一行说「未能通过蓝牙获取车机热点」，「填写热点名称和密码」是主的、「重试」是次的；表单不自己弹', JSON.stringify(flow));
  await soft(click(`#ios .content [data-act="open-wifi-settings"]`, '「填写热点名称和密码」'));
  await sleep(300);
  check((await netGroup())?.sheet === true && (await bText()).includes('手机已连接车机热点时无需填写。填写后，开始投屏时如手机未连接车机热点，将由系统自动连接。'), '点了弹这一台的热点表单，页脚多一句为什么要填');
  await page.eval(`(() => { for (const [field, value] of [['name', 'Home-5G'], ['password', '12345678']]) { const el = document.querySelector('#ios [data-wifi="' + field + '"]'); if (!el) continue; el.focus(); el.value = value; el.dispatchEvent(new Event('input', { bubbles: true })); } return 1; })()`);
  await sleep(200);
  await soft(click(`#ios [data-act="wifi-save"]`, '热点表单的「保存」'));
  await sleep(300);
  flow = await netGroup();
  check(flow?.sheet === false && joiningLine.test(flow.text ?? ''), '存好接着请系统去连（不再经蓝牙问）：那一行写「正在连接车机热点（已等几秒 / 30 秒）」', JSON.stringify(flow));
  await soft(page.waitFor(`document.querySelector('#ios .home-row')?.innerText.includes('正在投屏')`, { what: '新流程：填好热点、连上、开投', timeout: 15000 }));
  // 蓝牙配对没完成：说的是配对，不笼统说「未能获取」；两个按钮照旧，点「重试」从头再来一遍
  await loadPreset('net-away-new');
  await page.eval(`(() => { live.world.bleOutcome = 'pairingFails'; return 1; })()`);
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」（这一回配对不成）'));
  await page.eval(`(() => { live.advance(3300); live.emit(); return 1; })()`);
  await sleep(200);
  const pairingAsked = (await netGroup())?.text;
  await page.eval(`(() => { live.advance(3200); live.emit(); return 1; })()`);
  await sleep(200);
  flow = await netGroup();
  check(pairingAsked === '请在车机和手机上确认配对' && flow?.text === '蓝牙配对未完成' && eq(flow.buttons, ['填写热点名称和密码', '重试']) && flow.sheet === false,
    '新流程：要配对时那一行写「请在车机和手机上确认配对」；配对没完成——说「蓝牙配对未完成」，同样两个按钮、表单不自己弹', JSON.stringify([pairingAsked, flow]));
  await soft(click(`#ios .content .home-retry`, '「重试」'));
  await sleep(200);
  flow = await netGroup();
  check(flow?.text === '正在通过蓝牙查找车机' && eq(flow.buttons, ['停止投屏']), '点「重试」：从在蓝牙里找车机那一步再来一遍', JSON.stringify(flow));
  // 车机不在跟前（没存过热点，蓝牙里从头到尾没有它）：点了之后那一行一直是「正在通过蓝牙查找车机」，听满 15 秒没听到是
  // 「未通过蓝牙发现车机」——从头到尾不说「连接」，也不说「未能获取车机热点」（一台车机都没碰到）。下面先说怎么让车机在蓝牙
  // 里露面，再是另一条路；两个按钮照旧（= CastCopy.bluetoothSearching / bluetoothCarNotHeard / bluetoothCarNotHeardAdvice）
  await loadPreset('net-away-not-heard');
  await page.eval(`(() => { speed = 0; live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); live.emit(); return 1; })()`);
  await sleep(200);
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」（车机不在跟前）'));
  const lookingFor = [];
  for (const ms of [200, 4800, 5000, 4800]) {
    lookingFor.push((await netGroup())?.text ?? null);
    await page.eval(`(() => { live.advance(${ms}); live.emit(); return 1; })()`);
    await sleep(200);
  }
  lookingFor.push((await netGroup())?.text ?? null);
  await page.eval(`(() => { live.advance(400); live.emit(); return 1; })()`);
  await sleep(200);
  flow = await netGroup();
  check(lookingFor.length === 5 && lookingFor.every((x) => x === '正在通过蓝牙查找车机') && flow?.text === '未通过蓝牙发现车机' && eq(flow.buttons, ['填写热点名称和密码', '重试'])
    && eq(flow.quiets, [false, true]) && flow.sheet === false
    && flow.footer === '请靠近车机，在车机上打开投屏应用并停留在其界面，然后重试。也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。',
    '车机不在跟前：点了之后 15 秒里那一行一直是「正在通过蓝牙查找车机」（不说「连接」），之后是「未通过蓝牙发现车机」、下面说怎么让车机露面，两个按钮照旧',
    JSON.stringify([lookingFor, flow]));
  await page.eval(`(() => { speed = 1; return 1; })()`);
  // 手机的个人热点开着：车机那一组下面说一句
  await loadPreset('net-hotspot-on');
  flow = await netGroup();
  check(flow?.text === '手机已连接车机热点' && flow.footer === '手机的个人热点已开启，车机可能改连手机热点而中断投屏。投屏时请关闭个人热点。', '新流程：个人热点开着——车机那一组下面说车机可能改连手机热点、投屏时请关闭', JSON.stringify(flow));
  await loadPreset('net-no-car');
  flow = await netGroup();
  const noCarTop = flow?.top;
  check(flow?.text === '已连接车机热点，未发现车机' && flow.glyph === true && flow.button === '开始投屏' && flow.disabled === false && flow.footer === '请在车机上打开投屏应用。' && flow.searching === false,
    '新流程：手机在车机热点上、车机上的投屏应用没开——说连着、没发现车机，叫人在车机上打开；「开始投屏」照样点得了', JSON.stringify(flow));
  await page.eval(`(() => { live.setCarOnline('headunit', true); live.advance(600); live.emit(); return 1; })()`);
  await sleep(400);
  flow = await netGroup();
  check(!!flow && flow.text !== '已连接车机热点，未发现车机' && (flow.button === '停止投屏' || (flow.button === '开始投屏' && flow.disabled === false)) && flow.top === noCarTop,
    '车机上的投屏应用开了：还是那一行、位置没动，能投了（开着自动连接时直接开投）', JSON.stringify([flow, noCarTop]));
  // ---------- 上次用的那一台没找到，也进得了它的详情（= BluetoothCarCard.detailCarKey + CastRoute.carDetails） ----------
  // 那一组的名字那一行点进这一台车机的详情：顶上只说「未在投屏」、没有按钮（开始投屏在首页那一组）；下面是它名下的设置——
  // 车机热点、屏幕 DPI 照它的键读写，不用先开始投屏、车不在跟前也改得了。办着的时候那一行不给进
  const awayDetail = async () => JSON.parse(await page.eval(`JSON.stringify((() => {
    const groups = [...document.querySelectorAll('#ios .content .group')], face = groups.find((g) => g.querySelector('.gh')?.innerText.trim() === '车载界面');
    return { title: document.querySelector('#ios .nav-title')?.innerText.trim() ?? null, back: document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null,
      head: document.querySelector('#ios .detail-head .t')?.innerText.trim() ?? null, buttons: [...document.querySelectorAll('#ios .content .btn-row:not([data-act="delete-car"])')].map((b) => b.innerText.trim()),
      rows: face ? [...face.querySelectorAll('.row')].map((r) => [r.querySelector('.t')?.innerText.trim() ?? null, r.querySelector('.trail')?.innerText.trim() ?? null, r.tagName === 'BUTTON' && !r.disabled]) : null,
      footer: face?.querySelector('.gf')?.innerText.trim() ?? '', last: groups.at(-1)?.innerText.trim() ?? null, stack: live.ui.castStack.join('/'), car: live.ui.detailCar };
  })())`));
  const carKey = 'easyconn.reverse|HU-0001', nameRow = `#ios .content .home-row[data-car]`;
  const manualReconnect = () => page.eval(`(() => { live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); live.emit(); return 1; })()`);
  await loadPreset('net-away');
  flow = await netGroup();
  check(flow?.car === carKey && flow.chevron === true && flow.plain === false, '上次用的那一台没找到：名字那一行带着这一台车机的键、有「>」，点得进去', JSON.stringify(flow));
  await click(nameRow, '上次用的那一台的名字那一行');
  let away = await awayDetail();
  check(eq([away.title, away.back, away.head, away.buttons, away.stack, away.car], ['我的车', '投屏', '未在投屏', [], 'session', carKey])
    && eq(away.rows, [['手机网络', '未连接车机热点', false], ['热点名称和密码', 'Home-5G', true], ['屏幕 DPI', '自动', true]])
    && away.footer === '' && away.last === '删除此车机' && (await page.eval(`live.snap.session == null && live.snap.receivers.rows.length === 0`)) === true,
    '没点过开始投屏、车机不在清单里，点进去就是它的详情：顶上「未在投屏」、没有按钮；「车载界面」那一组是它名下的车机热点、屏幕 DPI，都点得开（没有帧率上限）；「手机网络　未连接车机热点」下面不叫人自己去连；最下面是「删除此车机」', JSON.stringify(away));
  // 它的车机热点在这一页上真能改：点开是那张表单——名称看得见，存着的密码遮着、点眼睛能看；改了存在它名下；清得掉
  await click(`#ios .content .saved-wifi-row`, '「热点名称和密码」那一行');
  // 表单没开出来的话下面几步都只记一笔没过，不往下抛（抛了整份自检到此为止，后面的都看不到）
  const awaySheetUp = await wifiOpen();
  const awaySheet = awaySheetUp ? [await wifiState(), JSON.parse(await passwordField())] : null;
  await click(`#ios [data-act="wifi-reveal"]`, '「显示密码」');
  const awayShown = awaySheetUp ? JSON.parse(await passwordField()) : null;
  await soft(typeWifi('name', 'Car-AP-2'));
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  away = await awayDetail();
  check(!!awaySheet && eq([awaySheet[0].name, awaySheet[0].clear, awaySheet[0].save, awaySheet[1]], ['Home-5G', true, false, { type: 'password', value: '12345678' }]) && eq(awayShown, { type: 'text', value: '12345678' })
    && !(await wifiOpen()) && eq(away.rows?.[1], ['热点名称和密码', 'Car-AP-2', true]) && away.stack === 'session'
    && (await page.eval(`JSON.stringify(live.store.wifis?.['${carKey}'] ?? null)`)) === JSON.stringify({ name: 'Car-AP-2', password: '12345678' }),
    '在这一页改它的车机热点：表单里名称看得见，存着的密码遮着、点眼睛看得到；改了名称存好，表单收起、人还在这一页，存在这一台名下', JSON.stringify([awaySheet, awayShown, away.rows?.[1]]));
  await click(`#ios .content .saved-wifi-row`, '再点开「热点名称和密码」');
  await click(`#ios [data-act="wifi-clear"]`, '「清除车机热点信息」');
  await click(`#ios [data-act="dialog-wifi-clear"]`, '确认框里的「清除车机热点信息」');
  away = await awayDetail();
  check(!(await wifiOpen()) && eq(away.rows?.[1], ['热点名称和密码', '未填写', true]) && away.stack === 'session' && (await page.eval(`!('${carKey}' in (live.store.wifis ?? {}))`)) === true,
    '在这一页清掉它的车机热点：那一行回到「未填写」，人还在这一页', JSON.stringify(away.rows));
  // 屏幕 DPI 也存在它名下；二级页的返回写的是这一台的名字
  await click(`#ios .content [data-act="open-size"]`, '「屏幕 DPI」');
  const awayDpiBack = await page.eval(`document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? ''`);
  await click(`#ios [data-act="pick-dpi"][data-id="160"]`, '选 160');
  away = await awayDetail();
  check(awayDpiBack.includes('我的车') && eq(away.rows?.slice(2), [['屏幕 DPI', '160', true]]) && away.stack === 'session'
    && (await page.eval(`live.store.dpi?.['${carKey}'] === 160`)) === true,
    '在这一页改它的屏幕 DPI：二级页的返回写这一台的名字，选了回到这一页、存在它名下', JSON.stringify([awayDpiBack, away.rows]));
  await click(`#ios [data-act="back"]`, '返回首页');
  flow = await netGroup();
  check(flow?.text === '上次连接' && flow.button === '开始投屏' && flow.car === carKey, '返回首页：那一组照旧，从头到尾没开始过投屏', JSON.stringify(flow));
  // 办着的时候（点了「开始投屏」，正请系统去连它的热点）名字那一行不给进
  await manualReconnect();
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」'));
  await sleep(300);
  flow = await netGroup();
  check(flow?.button === '停止投屏' && flow.car === null && flow.plain === true && flow.chevron === false, '正在办：名字那一行不是能点进去的', JSON.stringify(flow));
  // ---------- 存着热点、车机不在跟前：等满时限没连上——「未找到车机」，只有「重试」（= CastFailure.Reason.carNotFound） ----------
  // 车机这一回哪里都没露面（网络上没找到、蓝牙里也没听到），人多半不在车旁边：不说热点有问题，不给「填写热点名称和密码」
  // （存着的那一份多半是对的），页脚不叫人去系统设置里连热点。等的那一段照旧说「正在连接车机热点」；车机在跟前的照旧连得上
  const notFoundDetail = () => page.eval(`(() => { const head = document.querySelector('#ios .detail-head');
    return head ? { head: head.querySelector('.t')?.innerText.trim() ?? null, why: head.querySelector('.s')?.innerText.trim() ?? null, failed: !!head.querySelector('.hist-mark.bad'),
      buttons: [...document.querySelectorAll('#ios .content .btn-row:not([data-act="delete-car"])')].map((b) => b.innerText.trim()), wifi: document.querySelector('#ios .saved-wifi-row .trail')?.innerText.trim() ?? null } : null; })()`);
  await loadPreset('net-away');
  await page.eval(`(() => { live.world.carNowhere = true; live.emit(); return 1; })()`);
  await soft(click(`#ios .content [data-act="join-cast"]`, '车机不在跟前时点「开始投屏」'));
  await page.eval(`(() => { live.advance(12000); live.emit(); return 1; })()`);
  await sleep(300);
  const awayWaiting = await netGroup();
  await page.eval(`(() => { live.advance(19000); live.emit(); return 1; })()`);
  await sleep(300);
  flow = await netGroup();
  const awayMark = await page.eval(`!!document.querySelector('#ios .home-row .hist-mark.bad')`);
  check(/^正在连接车机热点/.test(awayWaiting?.text ?? '') && eq(awayWaiting.buttons, ['停止投屏']) && flow?.text === '未找到车机' && awayMark === true && eq(flow.buttons, ['重试'])
    && flow.footer === '请确认车机已开机并在附近。' && flow.car === carKey && !/热点|密码|设置/.test(flow.text + flow.footer)
    && (await page.eval(`live.snap.session == null && live.snap.autoRetry == null && live.ui.joining == null`)) === true,
    '存着热点、车机不在跟前：等的那一段照旧「正在连接车机热点」，等满 30 秒说「未找到车机」（叹号）、只有「重试」，不给「填写热点名称和密码」，页脚「请确认车机已开机并在附近。」不提热点；不自己再试',
    JSON.stringify([awayWaiting, flow, awayMark]));
  // 之后蓝牙听到了车机（车机开好了、投屏应用打开了）：那一句和按钮照旧，页脚换成说已经发现了、请重试——人坐在车里、
  // 蓝牙刚听到它，不再写着「车机可能不在附近」；又听不到了换回去
  const notFoundGroup = () => page.eval(`(() => { const r = [...document.querySelectorAll('#ios .home-row')].find((x) => x.querySelector('.s')?.innerText.trim() === '未找到车机');
    const g = r?.closest('.group'); return g ? [[...g.querySelectorAll('.btn-row')].map((x) => x.innerText.trim()), g.querySelector('.gf')?.innerText.trim() ?? ''] : null; })()`);
  await page.eval(`(() => { live.world.bt = 'allowed'; live.world.bleCar = 'headunit'; live.emit(); return 1; })()`);
  await sleep(300);
  const heardAfterNotFound = await notFoundGroup();
  await page.eval(`(() => { live.world.bleCar = null; live.emit(); return 1; })()`);
  await sleep(300);
  const unheardAgain = await notFoundGroup();
  await page.eval(`(() => { live.world.bt = 'unknown'; live.emit(); return 1; })()`);
  await sleep(300);
  check(eq(heardAfterNotFound, [['重试'], '已通过蓝牙发现车机，请重试。']) && eq(unheardAgain, [['重试'], '请确认车机已开机并在附近。']),
    '说了「未找到车机」之后蓝牙听到了车机：页脚换成「已通过蓝牙发现车机，请重试。」，按钮照旧；又听不到了换回「请确认车机已开机并在附近。」',
    JSON.stringify([heardAfterNotFound, unheardAgain]));
  // 同一台车不摆两组（= CastPresentation.carsAtHome）：上次用的那一台没找到、蓝牙又听到了车机时，首页还是它那一组——没在办、
  // 办着、没成都是；只有手机已经在它的网络上（它那一行是灰的「已连接车机热点，未发现车机」）时让给蓝牙那一组，下面照旧
  // 「正在搜索车机」
  const oneGroup = {};
  const carGroupsNow = () => page.eval(`[[...document.querySelectorAll('#ios .home-row')].map((r) => [r.querySelector('.s')?.innerText.trim() ?? '',
    [...r.closest('.group').querySelectorAll('.btn-row')].map((b) => b.innerText.trim()).join('+')]), document.querySelector('#ios .content').innerText.includes('正在搜索车机')]`);
  const hearTheCar = async () => { await page.eval(`(() => { live.world.bt = 'allowed'; live.world.bleCar = 'headunit'; live.emit(); return 1; })()`); await sleep(300); };
  for (const preset of ['net-away', 'net-away-not-found', 'net-away-ble-failed', 'net-no-car']) {
    await loadPreset(preset);
    await hearTheCar();
    oneGroup[preset] = await carGroupsNow();
  }
  await loadPreset('net-away');
  await hearTheCar();
  await soft(click(`#ios .content [data-act="join-cast"]`, '蓝牙听到了车机时点上次那一台的「开始投屏」'));
  await page.eval(`(() => { live.advance(600); live.emit(); return 1; })()`);
  await sleep(300);
  oneGroup.going = await carGroupsNow();
  check(eq(oneGroup['net-away'], [[['上次连接', '开始投屏']], false]) && eq(oneGroup['net-away-not-found'], [[['未找到车机', '重试']], false])
    && oneGroup['net-away-ble-failed']?.[0].length === 1 && oneGroup['net-away-ble-failed'][0][0][0] === '未能通过蓝牙获取车机热点' && oneGroup['net-away-ble-failed'][1] === false
    && eq(oneGroup['net-no-car'], [[['蓝牙已发现', '开始投屏']], true])
    && oneGroup.going?.[0].length === 1 && oneGroup.going[0][0][1] === '停止投屏' && oneGroup.going[1] === false,
    '上次用的那一台没找到、蓝牙又听到了车机：还是它那一组（没在办、说了「未找到车机」、蓝牙没要到、点了正在办），不另摆「蓝牙已发现」；手机已在它的网络上时换成蓝牙那一组，下面照旧「正在搜索车机」',
    JSON.stringify(oneGroup));
  // 名下存着热点、蓝牙里听得到车机（= CastController.castToLastReceiverJoiningItsHotspot）：点了先经蓝牙向车机取一遍——屏上先是
  // 蓝牙那几句，取到的盖掉存着的，再去连；车机没答的退回用存着的去连，不说蓝牙没要到。蓝牙里听不到的照旧直接去连
  // 这一项掐着几个时刻看那一行的字：仿真的钟停住（speed=0），只跟着 advance 走
  const loadFrozen = async (preset) => {
    await load(`preset=${preset}&speed=0`);
    await page.waitFor(`typeof live !== 'undefined' && live.preset === ${JSON.stringify(preset)}`, { what: preset });
    await sleep(300);
  };
  const fetchFirst = {};
  for (const outcome of ['ok', 'noAnswer']) {
    await loadFrozen('net-away');
    await page.eval(`(() => { live.world.bleOutcome = '${outcome}'; return 1; })()`);
    await hearTheCar();
    await soft(click(`#ios .content [data-act="join-cast"]`, `蓝牙听到了车机时点上次那一台的「开始投屏」（${outcome}）`));
    const said = [];
    for (const ms of [600, 1200, 1500, 4000]) {
      await page.eval(`(() => { live.advance(${ms}); live.emit(); return 1; })()`);
      await sleep(250);
      said.push((await carGroupsNow())[0][0]?.[0]?.replace(/（.*$/, '') ?? null);
    }
    fetchFirst[outcome] = [said, await page.eval(`[live.store.wifis['easyconn.reverse|HU-0001']?.name ?? null, live.ui.joinFailed ?? null, live.snap.session?.peer?.identity ?? null]`)];
  }
  await loadFrozen('net-away');
  await soft(click(`#ios .content [data-act="join-cast"]`, '蓝牙里听不到车机时点上次那一台的「开始投屏」'));
  await page.eval(`(() => { live.advance(600); live.emit(); return 1; })()`);
  await sleep(250);
  fetchFirst.unheard = (await carGroupsNow())[0][0]?.[0]?.replace(/（.*$/, '') ?? null;
  check(eq(fetchFirst.ok, [['正在通过蓝牙连接车机', '正在获取车机热点', '正在连接车机热点', '已连接，正在等待车载界面'], ['Car-AP', null, 'HU-0001']])
    && eq(fetchFirst.noAnswer, [['正在通过蓝牙连接车机', '正在获取车机热点', '正在连接车机热点', '已连接，正在等待车载界面'], ['Home-5G', null, 'HU-0001']])
    && fetchFirst.unheard === '正在连接车机热点',
    '名下存着热点、蓝牙里听得到车机：点了先经蓝牙向车机取一遍（屏上先是蓝牙那两句），取到的盖掉存着的再去连；车机没答的用存着的去连、不说没要到；听不到的直接去连',
    JSON.stringify(fetchFirst));
  await loadPreset('net-away');
  await page.eval(`(() => { live.world.carNowhere = true; live.emit(); return 1; })()`);
  await soft(click(`#ios .content [data-act="join-cast"]`, '车机不在跟前时点「开始投屏」（回到「未找到车机」那一格）'));
  await page.eval(`(() => { live.advance(31000); live.emit(); return 1; })()`);
  await sleep(300);
  await click(nameRow, '「未找到车机」那一组的名字那一行');
  const awayWhy = await notFoundDetail();
  check(eq(awayWhy, { head: '未找到车机。', why: '车机可能不在附近或尚未开机。请靠近车机，确认其投屏应用已打开后重试。', failed: true, buttons: [], wifi: 'Home-5G' }),
    '点进去：顶上「未找到车机。」和建议（不说热点、密码有问题），这一页没有按钮（再试是回首页那一组点「重试」）；它存着的热点照旧在下面那一行，没让人改', JSON.stringify(awayWhy));
  await click(`#ios [data-act="back"]`, '返回首页');
  await click(`#ios .content .home-action[data-act="join-cast"]`, '首页那一组的「重试」');
  const awayAgain = await page.eval(`[live.ui.joining, live.ui.joinFailed ?? null]`);
  await page.eval(`(() => { live.advance(31000); live.emit(); return 1; })()`);
  await sleep(300);
  const awayStill = await netGroup();
  await page.eval(`(() => { live.world.carNowhere = false; live.emit(); return 1; })()`);
  await soft(click(`#ios .content [data-act="join-cast"]`, '车机回到跟前之后点「重试」'));
  await page.eval(`(() => { live.advance(6000); live.emit(); return 1; })()`);
  await sleep(300);
  check(eq(awayAgain, [carKey, null]) && awayStill?.text === '未找到车机' && eq(awayStill.buttons, ['重试'])
    && (await page.eval(`live.snap.session?.peer?.identity ?? null`)) === 'HU-0001',
    '「重试」再走一遍：车机还不在，又是「未找到车机」；车机回到跟前之后再点，连上、开投', JSON.stringify([awayAgain, awayStill]));
  // 说了「未找到车机」之后车机出现了（人走到车上、手机连上了它的热点）：自己连上，不用再点一下，那一句跟着翻篇
  // （= CastController.keepWantingTheCarTheUserAskedFor）
  await loadPreset('net-away-not-found');
  const beforeItCame = await netGroup();
  await page.eval(`(() => { live.world.carNowhere = false; live.world.addresses = 'wifi'; live.refreshLocalAddresses(); live.setCarOnline('headunit', true); live.advance(2500); live.emit(); return 1; })()`);
  await sleep(300);
  const afterItCame = await page.eval(`({ casting: live.snap.session?.peer?.identity ?? null, failed: live.ui.joinFailed ?? null, home: document.querySelector('#ios .content').innerText.includes('未找到车机') })`);
  check(beforeItCame?.text === '未找到车机' && eq(afterItCame, { casting: 'HU-0001', failed: null, home: false }),
    '说了「未找到车机」之后车机出现了：自己连上、不用再点「重试」，那一句不留着', JSON.stringify([beforeItCame?.text, afterItCame]));
  await load('preset=net-away-not-found&lang=en');
  const awayEn = await netGroup();
  check(awayEn?.text === 'The car wasn’t found' && eq(awayEn.buttons, ['Try Again']) && awayEn.footer === 'Make sure the car is switched on and nearby.',
    '场景「存过热点 · 车机不在跟前」（英文）：同一组三样', JSON.stringify(awayEn));
  // 经蓝牙没要到热点：进得去（在详情里填它的热点也行）
  await loadPreset('net-away-ble-failed');
  flow = await netGroup();
  check(flow?.text === '未能通过蓝牙获取车机热点' && flow.car === carKey && flow.chevron === true, '经蓝牙没要到热点：名字那一行进得去', JSON.stringify(flow));
  // 手机在它的热点上、车机上的投屏应用没开：「开始投屏」灰着，名字那一行照样进得去；它随后出现在清单里，这一页换成清单里那一行的
  // 详情，多出「开始投屏」
  await loadPreset('net-no-car');
  await manualReconnect();
  flow = await netGroup();
  await click(nameRow, '名字那一行');
  const beforeListed = await awayDetail();
  await page.eval(`(() => { live.setCarOnline('headunit', true); live.advance(600); live.emit(); return 1; })()`);
  await sleep(400);
  const afterListed = await awayDetail();
  check(flow?.disabled === false && flow.car === carKey && eq([beforeListed.head, beforeListed.buttons, beforeListed.rows?.[0]], ['未在投屏', [], ['手机网络', '已连接车机热点', false]])
    && eq([afterListed.title, afterListed.stack, afterListed.buttons, afterListed.car], ['我的车', 'session', ['开始投屏'], carKey]) && eq(afterListed.rows?.map((r) => r[0]), ['手机网络', '热点名称和密码', '屏幕 DPI']),
    '手机在它的热点上、车机没露面时名字那一行照样进得去；它随后出现在清单里，这一页留着、换成清单里那一行的详情，多出「开始投屏」', JSON.stringify([flow, beforeListed, afterListed]));
  // ---------- 蓝牙听到的车机（首页最前面那一组；= CastPresentation.bluetoothCar + BluetoothCarSection） ----------
  // 字照 CastCopy「蓝牙听到的车机」那一段。只有用户点了才碰车机；没成不自己重试；那一组不是能点进去的（还没有一次投屏，
  // 也认不出是哪一台、名下什么都没有）
  const bleCard = () => page.eval(`(() => {
    const gs = [...document.querySelectorAll('#ios .content section.group')], g = gs[0];
    if (!g) return null;
    const t = (el, sel) => el.querySelector(sel)?.innerText.trim() ?? null, sub = g.querySelector('.home-row .s'), btn = g.querySelector('.home-action');
    return { title: t(g, '.home-row .t'), sub: sub?.innerText.trim() ?? null, button: btn?.innerText.trim() ?? null, act: btn?.dataset.act ?? null, red: !!btn?.classList.contains('destructive'),
      footer: t(g, '.gf'), link: !!g.querySelector('[data-act="open-session"]'), cut: !!sub && sub.scrollWidth > sub.clientWidth + 1,
      next: gs[1] ? (gs[1].querySelector('.t')?.innerText.trim() ?? null) : null };
  })()`);
  const bleFooter = '开始投屏后，将通过蓝牙获取车机热点并连接。';
  const bleManual = '请在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。';
  await load('preset=ble-nearby&speed=0');
  let ble = await bleCard();
  check(!!ble && ble.title === '我的车' && ble.sub === '蓝牙已发现' && ble.button === '开始投屏' && ble.act === 'ble-start' && !ble.red && ble.footer === bleFooter,
    '蓝牙听到车机、手机没连它的热点：最前面一组——车机名字、「蓝牙已发现」（不提手机没连热点）、「开始投屏」，页脚说点了会怎样（不提配对）', JSON.stringify(ble));
  check(!!ble && !ble.link && !ble.cut && ble.next === '正在搜索车机', '那一组不是能点进去的（还没有一次投屏）；那一句一行放得下；下面照常是「正在搜索车机」（网络上没找到它）', JSON.stringify(ble));
  await load('preset=ble-car&speed=0');
  ble = await bleCard();
  check(!!ble && ble.title === '车机' && ble.sub === '蓝牙已发现', '广播里没带名字：叫「车机」', JSON.stringify(ble));
  for (const [preset, sub] of [['ble-car-going', '正在获取车机热点'], ['ble-car-pairing', '请在车机和手机上确认配对']]) {
    await load(`preset=${preset}&speed=0`);
    ble = await bleCard();
    check(!!ble && ble.title === '我的车' && ble.sub === sub && ble.button === '停止投屏' && ble.act === 'ble-cancel' && ble.red && ble.footer === null && !ble.cut,
      `办着（${sub}）：原地换一句，按钮是红的「停止投屏」，没有页脚，名字不换`, JSON.stringify(ble));
  }
  await load('preset=ble-car-failed&speed=0');
  ble = await bleCard();
  check(!!ble && ble.sub === '未能通过蓝牙获取车机热点' && ble.button === '重试' && ble.act === 'ble-retry' && !ble.red && ble.footer === bleManual && !ble.cut,
    '车机没给热点：说没成、给「重试」，页脚退回手动怎么连；不自己重试、不弹表单', JSON.stringify(ble));
  await load('preset=ble-car-pairing-failed&speed=0');
  ble = await bleCard();
  check(!!ble && ble.sub === '蓝牙配对未完成' && ble.button === '重试' && ble.footer === '请重试，并在车机和手机上选择「配对」。也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。',
    '配对没完成：先说再试时选「配对」，再说另一条路「也可…」手动连（两句不像两步都要做）', JSON.stringify(ble));
  // 走一遍：点开始 → 连蓝牙 → 获取热点 → 连热点 → 交给一次平常的投屏（那一组收起来）；半路点停止回到「听到了」；没成之后点重试重新走；
  // 选的协议不是亿连、正在投时那一组不出现
  const bleFlow = await page.eval(`(() => {
    const zh = copyOf('zh'), out = {}, P = (preset) => { const p = new Proto({}); p.applyPreset(preset); return p; };
    const card = (p) => { const c = bleCardB(p, zh); return c ? [c.row.state, c.row.text, c.row.action] : null; };
    let p = P('ble-nearby');
    out.heard = card(p);
    p.act('ble-start', {}, zh); out.reaching = card(p);
    p.advance(1300); out.asking = card(p);
    p.advance(1500); out.handing = card(p);
    p.advance(1500); p.advance(1300); out.handed = { card: card(p), session: !!p.snap.session, peer: p.snap.session?.peer.name ?? null };
    p = P('ble-nearby'); p.act('ble-start', {}, zh); p.advance(1300); p.act('ble-cancel', {}, zh); out.cancelled = card(p);
    p.advance(10000); out.staysCancelled = { card: card(p), session: !!p.snap.session };
    p = P('ble-car-failed'); out.failed = card(p); p.advance(10000); out.noRetryByItself = card(p);
    p.act('ble-retry', {}, zh); out.retried = card(p);
    p = P('ble-nearby'); p.act('protocol', { id: 'carlife' }, zh); p.advance(800); out.otherProtocol = card(p);
    // 点的时候听到着车机，这之后它不见了：听满一段没再听到
    p = P('ble-nearby'); p.world.bleOutcome = 'notHeard'; p.act('ble-start', {}, zh); out.goneAtFirst = card(p);
    p.advance(14900); out.goneStillTrying = card(p); p.advance(200); out.gone = [...(card(p) ?? []), bleCardB(p, zh)?.footer ?? null];
    // 这之后「听到着」到此为止：点「重试」先是「查找」；这时点停止，那一组收起来，不跳回「蓝牙已发现」
    p.act('ble-retry', {}, zh); out.goneRetry = card(p); p.advance(5000); out.goneRetryLater = card(p);
    p.act('ble-cancel', {}, zh); out.goneStopped = card(p);
    return out;
  })()`);
  check(eq(bleFlow.heard, ['idle', '蓝牙已发现', 'ble-start']) && eq(bleFlow.reaching, ['busy', '正在通过蓝牙连接车机', 'ble-cancel'])
    && eq(bleFlow.asking, ['busy', '正在获取车机热点', 'ble-cancel']) && eq(bleFlow.handing, ['busy', '正在连接车机热点', 'ble-cancel']),
    '点「开始投屏」：正在通过蓝牙连接车机 → 正在获取车机热点 → 正在连接车机热点，一步一句', JSON.stringify(bleFlow));
  check(bleFlow.handed.card === null && bleFlow.handed.session === true && bleFlow.handed.peer === '我的车', '拿到热点、连上之后交给一次平常的投屏：蓝牙那一组收起来，投的是这一台', JSON.stringify(bleFlow.handed));
  check(eq(bleFlow.cancelled, ['idle', '蓝牙已发现', 'ble-start']) && eq(bleFlow.staysCancelled.card, bleFlow.cancelled) && bleFlow.staysCancelled.session === false,
    '半路点「停止投屏」：回到「听到了」，之后什么都不再发生（不接着投）', JSON.stringify([bleFlow.cancelled, bleFlow.staysCancelled]));
  check(eq(bleFlow.failed, ['failed', '未能通过蓝牙获取车机热点', 'ble-retry']) && eq(bleFlow.noRetryByItself, bleFlow.failed) && eq(bleFlow.retried, ['busy', '正在通过蓝牙连接车机', 'ble-cancel']),
    '没成之后不自己重试；点「重试」才重新走', JSON.stringify([bleFlow.failed, bleFlow.noRetryByItself, bleFlow.retried]));
  check(bleFlow.otherProtocol === null, '选的投屏协议不是亿连：那一组不出现（点了也开不了投）', JSON.stringify(bleFlow.otherProtocol));
  // 从这一组点的：点的时候蓝牙里听到着车机，所以一起头就是「连接」，不先闪一句「查找」（上面 reaching 那一项）；这之后车机
  // 不见了、听满一段没再听到，收场同样是「未通过蓝牙发现车机」（= BluetoothCarConnection.Failure.carNotHeard）
  check(eq(bleFlow.goneAtFirst, ['busy', '正在通过蓝牙连接车机', 'ble-cancel']) && eq(bleFlow.goneStillTrying, bleFlow.goneAtFirst)
    && eq(bleFlow.gone, ['failed', '未通过蓝牙发现车机', 'ble-retry', '请靠近车机，在车机上打开投屏应用并停留在其界面，然后重试。也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。']),
    '蓝牙那一组点了之后车机不见了：听满 15 秒没再听到，说「未通过蓝牙发现车机」和怎么让它露面，不说「未能获取车机热点」', JSON.stringify([bleFlow.goneAtFirst, bleFlow.goneStillTrying, bleFlow.gone]));
  check(eq(bleFlow.goneRetry, ['busy', '正在通过蓝牙查找车机', 'ble-cancel']) && eq(bleFlow.goneRetryLater, bleFlow.goneRetry) && bleFlow.goneStopped === null,
    '刚说完「未通过蓝牙发现车机」再点「重试」：那一行是「查找」，不是「连接」；这时点停止，那一组收起来，不跳回「蓝牙已发现」', JSON.stringify([bleFlow.goneRetry, bleFlow.goneRetryLater, bleFlow.goneStopped]));
  // 交给投屏之后（= CastController.castToCarHeardOverBluetooth）：拿一台暂定的接收端开投，等手机连上车机刚给的热点、在上面找到车机，
  // 再换成真的那一台照常连。这一段是那一次投屏自己的那一组在说话
  await load('preset=ble-cast-joining&speed=0');
  ble = await bleCard();
  check(!!ble && ble.title === '我的车' && /^正在连接车机热点（\d+ \/ 30 秒）$/.test(ble.sub ?? '') && ble.button === '停止投屏' && ble.act === 'stop' && ble.red && ble.link && !ble.cut,
    '拿到热点、交给投屏：是那一次投屏自己的那一组——名字是蓝牙里听到的，「正在连接车机热点」，能停、能点进详情', JSON.stringify(ble));
  check(await page.eval(`!!document.querySelector('#ios .content section.group .state-mark:not(.warn)') && !document.querySelector('#ios .content section.group .home-row .s.warn-text')`),
    '「正在连接车机热点」是进度：转圈，不用断线的颜色');
  const bleCast = await page.eval(`(() => {
    const zh = copyOf('zh'), out = {}, P = (preset) => { const p = new Proto({}); p.applyPreset(preset); return p; };
    const peer = (p) => { const x = p.snap.session?.peer; return x ? [x.id === 'bluetooth', x.origin ?? null, x.identity ?? null, p.snap.session.phase.kind] : null; };
    const key = CAR_MEMORY.sinkID + '|' + CAR_MEMORY.identity;
    let p = P('ble-cast-joining');
    out.joining = peer(p); out.notSavedYet = !p.store.wifis?.[key];
    p.advance(2500); out.located = peer(p); out.locatedIsTheCar = p.snap.session?.peer.identity === CAR_MEMORY.identity; out.stillNotSaved = !p.store.wifis?.[key];
    p.advance(8000); out.streaming = [p.snap.session?.phase.kind ?? null, p.snap.session?.peer.identity === CAR_MEMORY.identity, !!p.store.wifis?.[key], p.snap.lastFailure];
    p = P('ble-cast-joining'); p.advance(1100); p.act('stop', {}, zh);
    out.stopped = { session: !!p.snap.session, failure: p.snap.lastFailure, card: bleCardB(p, zh)?.row.text ?? null, saved: !!p.store.wifis?.[key] };
    p.advance(60000); out.staysStopped = { session: !!p.snap.session, failure: p.snap.lastFailure };
    for (const [name, outcome] of [['never', 'neverJoins'], ['notFound', 'carNotFound']]) {
      p = P('ble-nearby'); p.world.bleOutcome = outcome; p.act('ble-start', {}, zh); p.advance(3100);
      const before = peer(p), t0 = p.vt;
      while (p.snap.session && p.vt - t0 < 60000) p.advance(500);
      out[name] = { before, afterMs: p.vt - t0, failure: p.snap.lastFailure && [p.snap.lastFailure.stage, p.snap.lastFailure.reason], failed: p.snap.failedPeer && [p.snap.failedPeer.id, p.snap.failedPeer.origin],
        onWiFi: p.snap.localAddresses.some((a) => a.interfaceName === 'en0'), saved: !!p.store.wifis?.[key] };
    }
    return out;
  })()`);
  check(eq(bleCast.joining, [true, 'bluetooth', null, 'waitingForLink']) && bleCast.notSavedYet === true,
    '交给投屏的那一刻：接收端是暂定的那一台（没有地址、没有身份），在等手机连上车机热点；车机给的 Wi‑Fi 还没记到谁名下', JSON.stringify(bleCast));
  check(!!bleCast.located && bleCast.located[0] === false && bleCast.located[1] === null && bleCast.locatedIsTheCar === true && bleCast.stillNotSaved === true,
    '手机连上了、在车机热点上找到了车机：这一次投屏的接收端换成真的那一台（Wi‑Fi 这时还没记）', JSON.stringify([bleCast.located, bleCast.locatedIsTheCar, bleCast.stillNotSaved]));
  check(eq(bleCast.streaming, ['streaming', true, true, null]), '照常连上、出了画面：车机给的那一组 Wi‑Fi 这时才记到那台车机名下', JSON.stringify(bleCast.streaming));
  check(bleCast.stopped.session === false && bleCast.stopped.failure === null && bleCast.stopped.card === '蓝牙已发现' && bleCast.stopped.saved === false
    && bleCast.staysStopped.session === false && bleCast.staysStopped.failure === null,
    '连热点的时候点「停止投屏」：这一次收掉、不算失败，回到「听到了」；之后什么都不再发生，Wi‑Fi 也不记', JSON.stringify([bleCast.stopped, bleCast.staysStopped]));
  check(eq(bleCast.never.failure, ['link', 'phoneHasNoLocalNetwork']) && eq(bleCast.never.failed, ['bluetooth', 'bluetooth']) && Math.abs(bleCast.never.afterMs - 30000) <= 1000 && bleCast.never.saved === false,
    '手机一直没连上车机热点：等满 30 秒这一次以失败结束，失败的是暂定的那一台；Wi‑Fi 不记', JSON.stringify(bleCast.never));
  check(eq(bleCast.notFound.failure, ['link', 'receiverUnreachable']) && eq(bleCast.notFound.failed, ['bluetooth', 'bluetooth']) && bleCast.notFound.onWiFi === true
    && Math.abs(bleCast.notFound.afterMs - 21500) <= 1000 && bleCast.notFound.saved === false,
    '连上了车机热点、20 秒里在上面没找到车机：这一次以失败结束，失败的还是暂定的那一台', JSON.stringify(bleCast.notFound));
  // 那一次没成之后（= CastCopy.reasonMessage(_:overBluetooth:) + CastPresentation.homeWithBluetoothCar）：
  // 两种原因换一句；蓝牙还听得到车机时两组收成一组
  const bleUsual = { never: '手机无可用的 Wi‑Fi 或热点网络', notFound: '无法访问车机' };
  for (const [preset, sub, footer, advice] of [
    ['ble-cast-not-joined', '手机未能连接车机热点', '请靠近车机后重试，CastLink 将自动连接车机热点。', '请靠近车机后重试，CastLink 将自动连接车机热点。'],
    // 热点是车机刚在蓝牙里给的：它的投屏应用开着，建议是退出重开（不是「打开」）
    ['ble-cast-car-not-found', '未找到车机上的投屏应用', '手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。', '手机已连接车机热点。请在车机上退出并重新打开投屏应用，然后重试。'],
  ]) {
    await load(`preset=${preset}&speed=0`);
    ble = await bleCard();
    const groups = await page.eval(`[...document.querySelectorAll('#ios .content section.group')].map((g) => g.querySelector('.t')?.innerText.trim() ?? null)`);
    check(!!ble && ble.title === '我的车' && ble.sub === sub && ble.button === '重试' && ble.act === 'ble-retry' && !ble.red && ble.footer === footer && !ble.cut,
      `蓝牙那一次没成（${sub}）、蓝牙还听得到车机：一组——那一次没成的那一句、「重试」（再走一遍蓝牙），页脚说这一次怎么办`, JSON.stringify(ble));
    check(groups.filter((t) => t === '我的车').length === 1 && ble.next === '正在搜索车机', '同一台车只有一组：暂定那一台留下的那一行不再单独出现', JSON.stringify(groups));
    check(![bleUsual.never, bleUsual.notFound].includes(ble.sub), '不说平常那一句（手机这时多半连着别的 Wi‑Fi / 已经在车机热点上了）', ble.sub);
    check(ble.link === true, '并进来的那一次有详情：那一行能点进去');
    await click('#ios .content section.group [data-act="open-session"]', '点那一行');
    const detail = await page.eval(`(() => { const head = document.querySelector('#ios .content .detail-head'), g = head?.closest('section.group');
      return { status: head?.querySelector('.t')?.innerText.trim() ?? null, why: head?.querySelector('.s')?.innerText.trim() ?? null, buttons: g ? g.querySelectorAll('button').length : -1 }; })()`);
    check(detail.status === sub && detail.why === advice && detail.buttons === 0,
      '详情里：同一句，说明只有这一次的建议——不补「车机已不在列表中…」（它从来没在列表里）；没有按钮（它没有地址，再试是首页那一组的「重试」）', JSON.stringify(detail));
  }
  await load('preset=ble-cast-not-joined-gone&speed=0');
  ble = await bleCard();
  check(!!ble && ble.title === '我的车' && ble.sub === '手机未能连接车机热点' && ble.button === '开始投屏' && ble.act === 'cast-pick' && ble.footer === null && ble.link
    && await page.eval(`document.querySelector('#ios .content section.group .home-action').disabled`),
    '之后蓝牙也听不到车机了：那一组不在，暂定那一台留下的那一行照旧自己说——同一句，按钮是灰的（它没有地址）', JSON.stringify(ble));
  const bleMerged = await page.eval(`(() => {
    const zh = copyOf('zh'), en = copyOf('en'), out = {}, P = (preset) => { const p = new Proto({}); p.applyPreset(preset); return p; };
    const card = (p, L = zh) => { const c = bleCardB(p, L); return c ? [c.row.state, c.row.text, c.row.action, c.footer] : null; };
    let p = P('ble-cast-not-joined');
    out.english = [card(p, en)?.[1], card(P('ble-cast-car-not-found'), en)?.[1], card(P('ble-cast-car-not-found'), en)?.[3]];
    p.act('ble-retry', {}, zh); out.retrying = card(p); p.advance(1300); out.asking = card(p);
    p.act('ble-cancel', {}, zh); out.cancelled = card(p);
    p = P('ble-cast-not-joined'); p.world.bleOutcome = 'noAnswer'; p.act('ble-retry', {}, zh); p.advance(2800); out.failedAgain = card(p);
    p = P('ble-cast-not-joined'); p.world.bleOutcome = 'ok'; p.act('ble-retry', {}, zh); p.advance(3100); out.again = { card: card(p), failure: p.snap.lastFailure, session: p.snap.session?.peer.origin ?? null };
    // 别的原因照那一次失败自己的说法和建议
    p = P('ble-cast-not-joined'); p.snap.lastFailure = { ...p.snap.lastFailure, reason: 'receiverDidNotCallBack' }; out.other = card(p);
    out.otherUsual = zh.reason.receiverDidNotCallBack;
    // 失败的是网络上找到的车机：和蓝牙那一组不相干
    p = P('fail-unreachable'); p.world.bt = 'allowed'; p.world.bleCar = 'family'; p.emit(); out.network = { card: card(p), rows: homeRowsB(p, zh, 'zh').rows.map((x) => [x.title, x.text]) };
    // 连上了车机热点、没找到车机，之后蓝牙也听不到了，这一路又要带 Wi‑Fi：暂定那一台留下的那一行照旧说原因
    p = P('ble-cast-car-not-found'); p.world.bleCar = null; p.snap.selectedSource = 'carplay.same-device';
    out.leftoverOnWiFi = { overWiFi: castsOverWiFiB(p), rows: homeRowsB(p, zh, 'zh').rows.map((x) => [x.text, x.action, !!x.canAct]) };
    return out;
  })()`);
  check(bleMerged.leftoverOnWiFi.overWiFi === true && eq(bleMerged.leftoverOnWiFi.rows, [['未找到车机上的投屏应用', 'start', false]]),
    '暂定那一台留下的那一行不换成「设置车机热点」：它名下什么都不记，Wi‑Fi 是车机在蓝牙里给的', JSON.stringify(bleMerged.leftoverOnWiFi));
  check(eq(bleMerged.english, ['The phone didn’t join the car’s hotspot', 'The car’s projection app wasn’t found', 'The phone is on the car’s hotspot. Close and reopen the projection app on the car, then try again.']),
    '英文同 CastCopy', JSON.stringify(bleMerged.english));
  check(eq(bleMerged.retrying?.slice(0, 3), ['busy', '正在通过蓝牙连接车机', 'ble-cancel']) && eq(bleMerged.asking?.slice(0, 3), ['busy', '正在获取车机热点', 'ble-cancel']),
    '并成一组之后点「重试」：再走一遍蓝牙，这一组说它自己的话（上一次留下的那一行照样不单独出现）', JSON.stringify([bleMerged.retrying, bleMerged.asking]));
  check(eq(bleMerged.cancelled?.slice(0, 3), ['failed', '手机未能连接车机热点', 'ble-retry']), '半路点停止：回到并着的样子（上一次没成的那一句还在）', JSON.stringify(bleMerged.cancelled));
  check(eq(bleMerged.failedAgain?.slice(0, 3), ['failed', '未能通过蓝牙获取车机热点', 'ble-retry']), '这一回在蓝牙那一段就没成：说这一回自己的原因，不是上一次的', JSON.stringify(bleMerged.failedAgain));
  check(bleMerged.again.card === null && bleMerged.again.failure === null && bleMerged.again.session === 'bluetooth', '重试又交给了投屏：上一次的失败清掉，是新的这一次在说话', JSON.stringify(bleMerged.again));
  check(!!bleMerged.other && bleMerged.other[1] === bleMerged.otherUsual[0].replace(/。$/, '') && bleMerged.other[3] === bleMerged.otherUsual[1],
    '别的原因：那一句和页脚都照那一次失败自己的（不一律写手动怎么连）', JSON.stringify([bleMerged.other, bleMerged.otherUsual]));
  check(!!bleMerged.network.card && bleMerged.network.card[0] === 'idle' && bleMerged.network.rows.some(([, text]) => text === '无法访问车机'),
    '失败的是网络上找到的车机：和蓝牙那一组不相干——那一组照旧是「听到了」，那一台的失败那一行一行不少、照平常的说', JSON.stringify(bleMerged.network));

  // ---------- 在预览上操作车载界面（= PreviewOperation + PreviewOperationView） ----------
  // 卡片预览右上角一个「操作」：单独的按钮（不套在预览那个按钮里）；占位、显示、暂停三种样子里都在同一个位置，点按区不小于 44 × 44
  const opEntry = () => page.eval(`(() => {
    const op = document.querySelector('#ios .preview-op'), pv = document.querySelector('#ios .preview');
    if (!op || !pv) return null;
    const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const r = op.getBoundingClientRect(), p = pv.getBoundingClientRect();
    return { text: op.innerText.trim(), label: op.getAttribute('aria-label'), disabled: op.disabled, inside: pv.contains(op), w: Math.round(r.width / s), h: Math.round(r.height / s),
      right: Math.round((p.right - r.right) / s), top: Math.round((r.top - p.top) / s) };
  })()`);
  const opEntries = [];
  for (const preset of ['preview-home', 'preview-live', 'preview-paused']) { await load(`preset=${preset}&speed=0`); opEntries.push(await opEntry()); }
  check(opEntries.every((e) => e && e.text === '操作' && e.label === '操作车载界面' && !e.disabled && !e.inside && e.w >= 44 && e.h >= 44 && e.right === 0 && e.top === 0),
    '卡片预览右上角的「操作」：占位、显示、暂停三种样子里都在同一个位置，单独一个按钮（不套在预览那个按钮里），点按区不小于 44 × 44', JSON.stringify(opEntries));
  await load('preset=preview-connecting&speed=0');
  const opConnecting = await opEntry();
  check(!!opConnecting && opConnecting.disabled === true && opConnecting.right === 0 && opConnecting.top === 0, '还在连接：「操作」留在原处、点不了（没有当前的画面）', JSON.stringify(opConnecting));
  await click(`#ios .preview-op`, '还在连接时点「操作」');
  check((await page.eval(`live.ui.stage ?? null`)) === null, '还在连接：点了也不打开');
  // 点「操作」：整屏那一页。量的都是这一页自己坐标系里的位置（整块转了 90° 也一样）
  const stageView = () => page.eval(`(() => {
    const st = document.querySelector('#ios .pstage');
    if (!st) return null;
    const pic = st.querySelector('.pstage-picture'), layer = st.closest('.pstage-layer'), ios = document.querySelector('#ios').getBoundingClientRect();
    const box = (el) => [el.offsetLeft, el.offsetTop, el.offsetWidth, el.offsetHeight];
    const within = (inner, outer) => inner.left >= outer.left - 1 && inner.top >= outer.top - 1 && inner.right <= outer.right + 1 && inner.bottom <= outer.bottom + 1;
    const l = layer.getBoundingClientRect();
    // 每个按钮在屏上离手机四边各多远（左、上、右、下；整块转了 90° 之后的位置）
    const edges = (el) => { const r = el.getBoundingClientRect(); return [r.left - ios.left, r.top - ios.top, ios.right - r.right, ios.bottom - r.bottom].map((n) => Math.round(n)); };
    return { rot: Number(st.dataset.rot), size: [st.offsetWidth, st.offsetHeight], phone: [Math.round(ios.width), Math.round(ios.height)], title: st.querySelector('.pstage-title')?.innerText.trim() ?? null,
      buttons: [...st.querySelectorAll('button')].map((b) => ({ text: b.innerText.trim(), on: b.classList.contains('on'), box: box(b), edges: edges(b) })),
      picture: box(pic), ratio: pic.offsetWidth / pic.offsetHeight, operating: pic.classList.contains('operating'), touchable: pic.hasAttribute('data-stage-picture'), label: pic.getAttribute('aria-label'),
      notice: st.querySelector('.pstage-notice')?.innerText.trim() ?? null, text: st.innerText, statusBar: !!st.querySelector('.sb'),
      covers: l.left <= ios.left + 0.5 && l.top <= ios.top + 0.5 && l.right >= ios.right - 0.5 && l.bottom >= ios.bottom - 0.5,
      fits: within(st.getBoundingClientRect(), ios), mode: live.ui.stage?.mode, preview: live.ui.previewMode };
  })()`);
  const stageOK = (v, what) => {
    const [px, py, pw, ph] = v.picture, [sw, sh] = v.size;
    // 控件都在画面外面：每个按钮整个在画面上边以上；每个按钮不小于 44 × 44、整个在这一页里；画面按比例、整个在这一页里
    const clear = v.buttons.every((b) => b.box[1] + b.box[3] <= py && b.box[2] >= 44 && b.box[3] >= 44 && b.box[0] >= 0 && b.box[0] + b.box[2] <= sw);
    const picture = Math.abs(v.ratio - 1904 / 672) < 0.02 && px >= 0 && py >= 0 && px + pw <= sw + 1 && py + ph <= sh + 1;
    check(v.covers && v.fits && clear && picture && !v.text.includes('停止投屏') && !v.text.includes('×'),
      `${what}：盖住整个屏、放得下；控件都在画面外面、不小于 44 × 44；画面按 1904 × 672 的比例、不拉伸；没有「停止投屏」`, JSON.stringify({ ...v, text: undefined }));
    // 每个按钮在屏上都整个在安全区里面（真机上竖放时那一排落在状态栏和摄像头那一条里，点不到）。
    // 安全区外面系统占的（左、上、右、下）：手机竖着时上面状态栏 54、底下横条 34；横着时两边各 59、底下 21。
    // 那一排靠着的那一边（没转在上，顺时针转了在右，逆时针转了在左）再让开 8 点（= PreviewStageLayout.barMargin）
    const outside = v.phone[0] < v.phone[1] ? [0, 54, 0, 34] : [59, 0, 59, 21], barSide = v.rot === 90 ? 2 : v.rot === -90 ? 0 : 1;
    const safe = v.buttons.every((b) => b.edges.every((d, side) => d >= outside[side] + (side === barSide ? 8 : 0) - 1));
    check(safe, `${what}：每个按钮在屏上都整个在安全区里面（状态栏、摄像头、底下横条都不压），那一排靠着的那一边再让开 8 点`,
      JSON.stringify({ rot: v.rot, phone: v.phone, edges: v.buttons.map((b) => [b.text, ...b.edges]) }));
  };
  await load('preset=preview-home&speed=0');
  await click(`#ios .preview-op`, '占位时点「操作」');
  let staged = await stageView();
  check(!!staged && staged.mode === 'operate' && staged.preview === 'live' && staged.rot === 90 && eq(staged.size, [844, 390]) && staged.title === '我的车'
    && eq(staged.buttons.map((b) => b.text), ['观看', '操作', '竖屏', '完成']) && eq(staged.buttons.map((b) => b.on), [false, true, false, false])
    && staged.operating && staged.touchable && staged.label === '车载界面，操作中' && staged.notice === null && !staged.statusBar,
    '点「操作」：整屏打开，预览先播起来，直接就是「操作」、横屏（手机竖着拿：整块顺时针转 90°）；字只有车机的名字、「观看」「操作」「竖屏」「完成」', JSON.stringify({ ...staged, text: undefined }));
  if (staged) stageOK(staged, '整屏 · 横屏');
  // 画面上的触摸：换成画面里的比例送出去（= PreviewTouchMapper）。合成的指针事件按屏幕上的位置发，整块转了 90° 时位置跟着转
  const touch = (phase, u, v, finger = 1) => page.eval(`(() => {
    const pic = document.querySelector('#ios .pstage-picture'), log = () => live.ui.touches?.log ?? [];
    // 整屏那一页没开着（不该这样）：这一下发不出去，照实回，别让整份自检停在这里
    if (!pic) return { n: log().length, last: null, closed: true };
    const rot = Number(pic.closest('.pstage').dataset.rot), r = pic.getBoundingClientRect();
    const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
    const w = pic.offsetWidth * s, h = pic.offsetHeight * s, x = ${u} * w, y = ${v} * h;
    const [sx, sy] = rot === 90 ? [h - y, x] : rot === -90 ? [y, w - x] : [x, y];
    const target = ${JSON.stringify(phase)} === 'began' ? document.elementFromPoint(r.left + sx, r.top + sy) : pic;
    const type = { began: 'pointerdown', moved: 'pointermove', ended: 'pointerup', cancelled: 'pointercancel' }[${JSON.stringify(phase)}];
    target?.dispatchEvent(new PointerEvent(type, { bubbles: true, cancelable: true, pointerId: ${finger}, clientX: r.left + sx, clientY: r.top + sy }));
    return { n: log().length, last: log().at(-1) ?? null };
  })()`);
  const near = (t, phase, slot, x, y) => !!t.last && t.last.phase === phase && t.last.slot === slot && Math.abs(t.last.x - x) < 0.01 && Math.abs(t.last.y - y) < 0.01;
  const drag = [await touch('began', 0.25, 0.5), await touch('moved', 0.6, 0.4), await touch('moved', 1.3, -0.2), await touch('ended', 1.3, -0.2)];
  check(near(drag[0], 'began', 0, 0.25, 0.5) && near(drag[1], 'moved', 0, 0.6, 0.4) && near(drag[2], 'moved', 0, 1, 0) && near(drag[3], 'ended', 0, 1, 0) && drag[3].n === 4,
    '操作 · 横屏：按下、拖动、抬起都换成画面里的比例送出去；拖出画面的贴着边接着算', JSON.stringify(drag));
  const band = await touch('began', 0.5, -0.15, 2);
  check(band.n === 4, '按下落在画面外面的黑边上：不算', JSON.stringify(band));
  await touch('ended', 0.5, -0.15, 2);
  const fingers = [await touch('began', 0.2, 0.2, 5), await touch('began', 0.8, 0.8, 6), await touch('began', 0.5, 0.5, 7), await touch('moved', 0.5, 0.6, 7),
    await touch('ended', 0.2, 0.2, 5), await touch('began', 0.4, 0.4, 8), await touch('ended', 0.8, 0.8, 6), await touch('ended', 0.4, 0.4, 8), await touch('ended', 0.5, 0.6, 7)];
  check(near(fingers[0], 'began', 0, 0.2, 0.2) && near(fingers[1], 'began', 1, 0.8, 0.8) && fingers[2].n === fingers[1].n && fingers[3].n === fingers[1].n
    && near(fingers[4], 'ended', 0, 0.2, 0.2) && near(fingers[5], 'began', 0, 0.4, 0.4) && near(fingers[6], 'ended', 1, 0.8, 0.8) && near(fingers[7], 'ended', 0, 0.4, 0.4) && fingers[8].n === fingers[7].n,
    '两根手指各占一个槽（0、1），第三根到它抬起为止都不理；抬起的槽下一根接着用', JSON.stringify(fingers.map((f) => [f.n, f.last?.phase, f.last?.slot])));
  // 「观看」：触摸不送，画面外面没有蓝框；从「操作」切走时还按着的手指替用户放开，它后面的抬起不再算数
  const held = await touch('began', 0.3, 0.7, 9);
  await click(`#ios .pstage [data-act="stage-mode"][data-id="watch"]`, '手指还按着时切到「观看」');
  const released = await page.eval(`(() => { const log = live.ui.touches?.log ?? []; return { n: log.length, last: log.at(-1) ?? null }; })()`);
  staged = await stageView();
  check(near(held, 'began', 0, 0.3, 0.7) && released.n === held.n + 1 && near(released, 'cancelled', 0, 0.3, 0.7), '从「操作」切到「观看」：还按着的手指补一个「取消」，位置是它最后报的那一点', JSON.stringify(released));
  check(!!staged && staged.mode === 'watch' && !staged.operating && !staged.touchable && staged.label === '投屏画面' && eq(staged.buttons.map((b) => b.on), [true, false, false, false]),
    '「观看」：画面外面没有蓝框，旁白不说「操作中」', JSON.stringify({ ...staged, text: undefined }));
  const watching = [await touch('ended', 0.3, 0.7, 9), await touch('began', 0.5, 0.5, 10), await touch('ended', 0.5, 0.5, 10)];
  check(watching.every((w) => w.n === released.n), '「观看」时轻点画面什么都不做；切走之前按着的那根手指晚到的抬起也不算', JSON.stringify(watching.map((w) => w.n)));
  check((await page.eval(`live.ui.previewMode`)) === 'live' && (await stageView()) !== null, '「观看」时轻点画面不暂停、不收起');
  // 切方向：按钮写的是点了之后变成什么；竖屏时同一排控件、上面是状态栏，画面按比例放、上下留黑
  await click(`#ios .pstage [data-act="stage-mode"][data-id="operate"]`, '切回「操作」');
  await click(`#ios .pstage [data-act="stage-rotate"]`, '「竖屏」');
  // 重画排在下一帧：机器忙的时候点完 120 毫秒还没画出来，量到的是转之前的那一页（这样红过一遍）——等它画出来再量
  await soft(page.waitFor(`document.querySelector('#ios .pstage')?.dataset.rot === '0'`, { what: '点「竖屏」之后那一页重画了', timeout: 10000 }));
  staged = await stageView();
  check(!!staged && staged.rot === 0 && eq(staged.size, [390, 844]) && eq(staged.buttons.map((b) => b.text), ['观看', '操作', '横屏', '完成']) && staged.statusBar && staged.title === null
    && staged.picture[2] === 390 && staged.mode === 'operate',
    '点「竖屏」：不转了，同一排控件（按钮改写「横屏」），上面是状态栏，画面占满宽、上下留黑；还是「操作」', JSON.stringify({ ...staged, text: undefined }));
  if (staged) stageOK(staged, '整屏 · 竖屏');
  const upright = [await touch('began', 0.25, 0.75, 11), await touch('ended', 0.9, 0.1, 11)];
  check(near(upright[0], 'began', 0, 0.25, 0.75) && near(upright[1], 'ended', 0, 0.9, 0.1), '操作 · 竖屏：位置照样对', JSON.stringify(upright));
  // 「完成」：回到首页那张卡，预览接着显示；方向留着上一次选的
  await click(`#ios .pstage [data-act="stage-done"]`, '「完成」');
  const afterDone = await previewBox();
  check((await stageView()) === null && !!afterDone && afterDone.picture && !afterDone.play, '点「完成」：整屏收起，卡片里的预览接着显示（不暂停）', JSON.stringify(afterDone));
  await click(`#ios .preview-op`, '再点「操作」');
  staged = await stageView();
  check(!!staged && staged.rot === 0 && staged.mode === 'operate', '再点开：还是「操作」，方向留着上一次选的（竖屏）', JSON.stringify({ ...staged, text: undefined }));
  // 车机屏幕上有人按着时按下：这一下作废（同一时刻只让先按下的一头操作），画面上说一句，两秒后撤；下一次按下成了也撤
  await load('preset=preview-operate&speed=0');
  await page.eval(`live.world.carTouching = true`);
  const before = (await touch('ended', 0.5, 0.5, 20)).n;
  const refused = [await touch('began', 0.5, 0.5, 21), await touch('moved', 0.6, 0.5, 21), await touch('ended', 0.6, 0.5, 21)];
  await sleep(200);
  staged = await stageView();
  check(refused.every((r) => r.n === before) && staged?.notice === '车机屏幕正在操作', '车机屏幕上有人按着时按下：这一段手势整段作废，画面上一句「车机屏幕正在操作」', JSON.stringify([refused.map((r) => r.n), staged?.notice]));
  if (staged) stageOK(staged, '整屏 · 车机正在操作');
  await page.eval(`live.advance(2100); live.emit();`);
  await sleep(200);
  check((await stageView())?.notice === null, '那一句两秒后撤掉');
  await touch('began', 0.5, 0.5, 22); await touch('ended', 0.5, 0.5, 22);
  await sleep(200);
  check((await stageView())?.notice === '车机屏幕正在操作', '车机还按着：再按还是那一句');
  await page.eval(`live.world.carTouching = false`);
  const accepted = [await touch('began', 0.5, 0.5, 23), await touch('ended', 0.5, 0.5, 23)];
  await sleep(200);
  check(near(accepted[0], 'began', 0, 0.5, 0.5) && (await stageView())?.notice === null, '车机放手之后按下成了：那一句当场撤掉', JSON.stringify(accepted));
  await load('preset=preview-operate-blocked&speed=0');
  check((await stageView())?.notice === '车机屏幕正在操作', '场景「车机正在操作」：画面上有那一句');
  // 自己收起的几种：这一次投屏收场了、App 退到后台再回来——不记着「刚才在操作」
  await load('preset=preview-operate&speed=0');
  await touch('began', 0.5, 0.5, 30);
  await page.eval(`live.stopCasting(); live.emit();`);
  await sleep(250);
  const endedLog = await page.eval(`live.ui.touches?.log.at(-1) ?? null`);
  check((await stageView()) === null && endedLog?.phase === 'cancelled', '点着的时候这一次投屏收场了：整屏收起，还按着的手指补「取消」', JSON.stringify(endedLog));
  // 断了在重连不收：内容源还在出画面，照样看得到、点得了；名字前面的点换成橙色，画面上写首页那一行的那一句。连回来那一句就撤
  await load('preset=preview-operate&speed=0');
  await page.eval(`live.interrupt(); live.emit();`);
  await sleep(250);
  staged = await stageView();
  const dot = () => page.eval(`(() => { const i = document.querySelector('#ios .pstage-title i'); return i ? getComputedStyle(i).backgroundColor : null; })()`);
  const whileReconnecting = [await touch('began', 0.5, 0.5, 31), await touch('ended', 0.5, 0.5, 31)];
  check(!!staged && staged.mode === 'operate' && staged.touchable && /^连接中断，正在重新连接/.test(staged.notice ?? '') && (await dot()) === 'rgb(255, 159, 10)'
    && near(whileReconnecting[0], 'began', 0, 0.5, 0.5) && (await opEntry())?.disabled === true,
    '断了在重连：整屏留着、照样点得了，画面上写「连接中断，正在重新连接…」，名字前面的点是橙色；卡片上的「操作」这时点不了（没点开的不让点开）', JSON.stringify([staged?.notice, await dot(), whileReconnecting]));
  if (staged) stageOK(staged, '整屏 · 断了在重连');
  await page.eval(`live.advance(12000); live.emit();`);
  await sleep(250);
  staged = await stageView();
  check(!!staged && staged.notice === null && (await dot()) === 'rgb(48, 209, 88)' && (await page.eval(`live.snap.session?.phase.kind`)) === 'streaming', '连回来：那一句撤掉，点回到绿色', JSON.stringify([staged?.notice, await dot()]));
  await load('preset=preview-operate&speed=0');
  await page.eval(`live.foreground(); live.emit();`);
  await sleep(250);
  check((await stageView()) === null && (await previewBox())?.placeholder === true, 'App 退到后台再回来：整屏收起，预览回到灰色的占位（要再点一次）', JSON.stringify(await previewBox()));
  // 手机本来就横着（没开方向锁）：横屏不用转；点「竖屏」转回去
  await load('preset=preview-operate&speed=0&orient=landscape');
  staged = await stageView();
  check(!!staged && staged.rot === 0 && eq(staged.size, [844, 390]) && staged.title === '我的车', '手机横着拿：横屏不用转', JSON.stringify({ ...staged, text: undefined }));
  if (staged) stageOK(staged, '手机横着 · 横屏');
  const flat = [await touch('began', 0.1, 0.9, 40), await touch('ended', 0.1, 0.9, 40)];
  check(near(flat[0], 'began', 0, 0.1, 0.9), '手机横着 · 横屏：位置照样对', JSON.stringify(flat));
  await click(`#ios .pstage [data-act="stage-rotate"]`, '手机横着时点「竖屏」');
  await soft(page.waitFor(`document.querySelector('#ios .pstage')?.dataset.rot === '-90'`, { what: '手机横着时点「竖屏」之后那一页重画了', timeout: 10000 }));
  staged = await stageView();
  check(!!staged && staged.rot === -90 && eq(staged.size, [390, 844]), '手机横着拿、要竖屏：整块逆时针转 90°', JSON.stringify({ ...staged, text: undefined }));
  if (staged) stageOK(staged, '手机横着 · 竖屏');
  const turned = [await touch('began', 0.25, 0.75, 41), await touch('ended', 0.25, 0.75, 41)];
  check(near(turned[0], 'began', 0, 0.25, 0.75), '手机横着 · 竖屏：位置照样对', JSON.stringify(turned));
  // 最大的几档字号（这一排的字号封了顶，不然竖放时一排放不下）、英文：控件还是一排、都在这一页里
  for (const [hash, what, words] of [['preset=preview-operate&speed=0&dt=3', '特大字号 · 横屏', ['观看', '操作', '竖屏', '完成']],
    ['preset=preview-operate-portrait&speed=0&dt=3', '特大字号 · 竖屏', ['观看', '操作', '横屏', '完成']],
    ['preset=preview-operate&speed=0&lang=en', '英文 · 横屏', ['View', 'Control', 'Portrait', 'Done']],
    ['preset=preview-operate-portrait&speed=0&lang=en', '英文 · 竖屏', ['View', 'Control', 'Landscape', 'Done']]]) {
    await load(hash);
    staged = await stageView();
    check(!!staged && eq(staged.buttons.map((b) => b.text), words) && new Set(staged.buttons.map((b) => b.box[1])).size === 1, `${what}：四个控件一排`, JSON.stringify(staged?.buttons));
    if (staged) stageOK(staged, what);
  }
  await load('preset=preview-live&speed=0&lang=en');
  check((await opEntry())?.text === 'Control' && (await opEntry())?.label === 'Control the in-car interface', '英文：入口写「Control」', JSON.stringify(await opEntry()));
  await load('preset=preview-home&speed=0&dt=1.9');
  const bigEntry = await opEntry();
  check(!!bigEntry && bigEntry.w >= 44 && bigEntry.h >= 44 && bigEntry.right === 0 && bigEntry.top === 0, '特大字号：入口还在预览右上角', JSON.stringify(bigEntry));
  // 出过画面之后手机把车载界面断开（= SourceActivity.isRecallingPhone）：源正在请它连回来，
  // 那一行说在重新连接、不再写分辨率，按钮照旧是「停止投屏」，详情说车机上停在最后一帧；30 秒没回来这一遍以失败结束
  await load('preset=phone-recall&speed=0');
  const recalling = await bText();
  const recallingRow = await page.eval(`document.querySelector('#ios .home-row')?.closest('section')?.innerText ?? ''`);
  check(recalling.includes('车载界面已断开，正在重新连接') && recalling.includes('停止投屏') && !recallingRow.includes('1904 × 672'),
    '出过画面之后手机断开：那一行说正在重新连接、不再写分辨率，按钮照旧是「停止投屏」', recalling.slice(0, 160));
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点那一行进详情');
  check((await bText()).includes('重新连接后画面自动恢复，恢复前车机显示最后一帧'), '详情说连回来画面自动继续、车机上停在最后一帧', (await bText()).slice(0, 200));
  await page.eval(`live.advance(30000); live.emit();`);
  await sleep(300);
  // 30 秒没回来：这一遍以「手机没有再连回来」收场。这一种过一会儿可能就好，App 隔几秒自己再试——详情顶上说几秒后再试、
  // 说明是刚才为什么没成、按钮「停止投屏」；点了停止才回到原因、怎么做和「重试」
  const gone = await bText();
  const goneButtons = () => page.eval(`[...document.querySelectorAll('#ios .content .detail-head ~ .btn-row')].map((b) => b.dataset.act).join(',')`);
  check(/未能连接，\d+ 秒后自动重试/.test(gone) && gone.includes('车载界面断开后未能重新连接') && !gone.includes('确认手机已连接 Wi‑Fi') && (await goneButtons()) === 'stop',
    '30 秒没回来：这一遍收场、App 自己再试——说几秒后再试和刚才为什么没成，按钮只有「停止投屏」', gone.slice(0, 200));
  await click(`#ios .content .detail-head ~ [data-act="stop"]`, '等着自动重试时的「停止投屏」');
  const goneStopped = await bText();
  check(goneStopped.includes('车载界面断开后未能重新连接') && goneStopped.includes('确认手机已连接 Wi‑Fi') && !/秒后自动重试/.test(goneStopped) && (await goneButtons()).split(',').includes('retry'),
    '点了停止：说手机没有再连回来和怎么做，给「重试」', goneStopped.slice(0, 200));
  await load('preset=home-casting&speed=0');
  await page.eval(`live.phoneDrops(true); live.advance(2000); live.emit();`);
  await sleep(300);
  check((await bText()).includes('车载界面已断开，正在重新连接'), '手机断开、源在请它连回来', (await bText()).slice(0, 160));
  await page.eval(`live.advance(3000); live.emit();`);
  await sleep(300);
  check((await bText()).includes('正在投屏 · 1904 × 672'), '连回来了：画面接着出，这一遍不断', (await bText()).slice(0, 160));
  // 点哪一台，详情说哪一台（= CastRoute.receiverDetails）：投着一台时点另一台，详情说那一台，不给开始也不给停止（先停那一台）；
  // 没在投时点一台，详情给「开始投屏」，点了就在这一页开始、按钮换成「停止投屏」
  await load('preset=cars-two-casting');
  await page.eval(`[...document.querySelectorAll('#ios .content .home-row')].find((b) => !b.innerText.includes('正在投屏'))?.click()`);
  await sleep(400);
  const otherCar = await bText();
  // 看的是按钮：页脚那一句「…开始投屏时如手机未连接车机热点…」里也有「开始投屏」四个字
  const otherButtons = await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content button')].map((b) => b.innerText.trim()))`);
  check(otherCar.includes('未在投屏') && !/"(开始投屏|停止投屏)"/.test(otherButtons), '投着一台时点另一台：详情说那一台，不给开始也不给停止', otherButtons.slice(0, 200));
  await load('preset=list');
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点「我的车」那一行');
  check((await bText()).includes('开始投屏') && !(await bText()).includes('停止投屏'), '没在投时点一台：详情说这一台，给「开始投屏」', (await bText()).slice(0, 160));
  await click(`#ios .content [data-act="cast-pick"]`, '详情里的「开始投屏」');
  await page.eval(`live.advance(3000); live.emit();`);
  await sleep(300);
  check((await bText()).includes('停止投屏') && (await page.eval(`live.ui.castStack.at(-1)`)) === 'session', '在详情里开始：留在这一页，按钮换成「停止投屏」', (await bText()).slice(0, 160));
  // 投给车机浏览器时，详情的说明写「打开以下任一地址」：地址就列在详情这一页上
  await load('preset=browser');
  check((await page.eval(`live.ui.castStack.at(-1) === 'session' && document.querySelectorAll('#ios .content .url').length > 0`)) === true && (await bText()).includes('以下任一地址'),
    '车机浏览器的详情：说明里说的那些地址就在这一页', (await bText()).slice(0, 160));
  // 手机这时什么本地网络都没有：地址那一块只一句，叫人连车机热点，不叫人开手机的个人热点——那一档车载界面一遍都没连上过，
  // 照「请开启个人热点」那一句做的话，等一分多钟也没有画面
  await page.eval(`live.world.addresses = 'none'; live.refreshLocalAddresses(); live.emit();`);
  await sleep(300);
  const noAddress = await bText();
  check(noAddress.includes('手机当前无可用的网络地址。请将手机连接到车机热点。') && !noAddress.includes('个人热点')
    && (await page.eval(`document.querySelectorAll('#ios .content .url').length`)) === 0,
    '车机浏览器、手机没有本地网络：一句叫人连车机热点，不叫人开个人热点', noAddress.slice(0, 200));
  // 手机未发起连接车载界面：说原因、「可以试」的建议，和一个直接去设置里填 Wi‑Fi 的按钮
  await load('preset=fail-phone');
  const phoneFail = await bText();
  check(phoneFail.includes('手机未能连接车载界面') && phoneFail.includes('可尝试：填写此车机热点的名称和密码') && !phoneFail.includes('请确认 MFi 证书可用'),
    '手机未发起连接：说原因，建议先填 Wi‑Fi，不指向证书', phoneFail.slice(0, 200));
  await click(`#ios [data-act="open-wifi-settings"]`, '「设置车机热点」');
  check((await page.eval(`live.ui.sheet?.kind === 'wifi' && !!document.querySelector('#ios [data-wifi="name"]')`)) === true, '点了就地弹出 Wi‑Fi 的表单');
  // Wi‑Fi 对不上的两种：当场说是哪一样不对；详情和首页那一行都先给「修改车机热点」，存好自动重试
  const detailButtons = () => page.eval(`[...document.querySelectorAll('#ios .detail-head ~ .btn-row')].map((b) => b.innerText.trim())`);
  // 两个按钮分主次（= CastDetail.prefersWiFiSettings）：哪一个是次要的样子
  const detailQuiet = () => page.eval(`[...document.querySelectorAll('#ios .detail-head ~ .btn-row')].map((b) => b.classList.contains('quiet'))`);
  await load('preset=fail-phone');
  check(eq(await detailButtons(), ['重试', '设置车机热点']) && eq(await detailQuiet(), [false, true]),
    '手机未发起连接：「重试」是主的、在前，「设置车机热点」在后、次要的样子（不摆两个一样重的按钮）', JSON.stringify([await detailButtons(), await detailQuiet()]));
  await load('preset=fail-wifi-name');
  const nameFail = await bText();
  check(nameFail.includes('保存的车机热点名称不匹配') && nameFail.includes('手机当前连接的并非此车机保存的网络，请改为投屏时手机所连车机热点的名称和密码')
    && eq(await detailButtons(), ['修改车机热点', '仍然重试']) && eq(await detailQuiet(), [false, true]),
    '车机热点名称不是手机连着的那个：当场说，详情里「修改车机热点」是主的、在前，「重试」退成次要的「仍然重试」', JSON.stringify([await detailButtons(), await detailQuiet()]));
  await click(`#ios [data-act="back"]`, '回首页');
  const homeFix = await page.eval(`document.querySelector('#ios .home-action')?.innerText.trim() ?? ''`);
  check(homeFix === '修改车机热点', '首页那一行的「重试」换成「修改车机热点」', homeFix);
  await click(`#ios .home-action[data-act="open-wifi-settings"]`, '首页那一行的「修改车机热点」');
  await typeWifi('name', '车机热点');
  await typeWifi('password', '87654321');
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  check((await page.eval(`!!live.snap.session && live.ui.sheet == null && live.store.wifis?.['easyconn.reverse|HU-0001']?.name === '车机热点'`)) === true, '存好表单收起，自动重试那一台');
  await load('preset=fail-wifi-name');
  await click(`#ios [data-act="open-wifi-settings"]`, '详情里的「修改车机热点」');
  await click(`#ios [data-act="sheet-cancel"]`, '「取消」');
  check((await page.eval(`!live.snap.session && !live.ui.afterWiFi`)) === true, '取消了就不重试');
  await load('preset=fail-wifi-password');
  const passwordFail = await bText();
  check(passwordFail.includes('手机未能连接保存的车机热点') && passwordFail.includes('可能因系统未能及时重新连接，或密码有误、未填写。请核对此处密码无误后') && passwordFail.includes('在手机「设置 › 无线局域网」中重新连接车机热点，然后返回 CastLink') && eq(await detailButtons(), ['修改车机热点', '仍然重试']) && eq(await detailQuiet(), [false, true]),
    '车机热点密码不对或没填：先说可能只是系统没来得及连回去，再说密码（名称密码都对、系统这一次连得慢也会落进来），先给改热点，「仍然重试」次要', passwordFail.slice(0, 200));
  // 手机本来就在车机热点上、App 主动断开 Wi‑Fi 重连之后没连回：和密码不对分开说；
  // 「重试」是主的，改车机热点留着、次要的样子（多半不是密码的事）
  await load('preset=fail-wifi-rejoin');
  const rejoinFail = await bText();
  check(rejoinFail.includes('重新连接车机热点超时') && rejoinFail.includes('为启动车载界面断开 Wi‑Fi 后，手机未能自动重新连接。') && rejoinFail.includes('若反复出现，再核对此处保存的密码')
    && !rejoinFail.includes('密码有误') && eq(await detailButtons(), ['重试', '修改车机热点']) && eq(await detailQuiet(), [false, true]),
    '重新连接车机热点超时：不说密码错，先叫人去设置里连回来再重试；「重试」是主的，「修改车机热点」次要', rejoinFail.slice(0, 200));
  // 手机已经回到车机热点（同一个网段）、等满时限也没连回投屏：和上面那一种分开说——
  // 不再叫人去系统设置里重连热点（它已经连着了）；「重试」是主的，改车机热点留着、次要的样子
  await load('preset=fail-wifi-rejoined');
  const rejoinedFail = await bText();
  check(rejoinedFail.includes('回到车机热点后未能连接车载界面') && rejoinedFail.includes('请重试；若反复出现，再核对此处保存的热点密码。')
    && !rejoinedFail.includes('无线局域网') && !rejoinedFail.includes('重新连接车机热点超时') && eq(await detailButtons(), ['重试', '修改车机热点']) && eq(await detailQuiet(), [false, true]),
    '已回到车机热点、没连回投屏：不叫人去系统设置里重连热点；「重试」是主的，「修改车机热点」次要', rejoinedFail.slice(0, 200));
  await load('preset=fail-hotspot');
  const hotspotFail = await bText();
  check(hotspotFail.includes('使用个人热点时未能连接车载界面') && hotspotFail.includes('车载界面尚未通过此方式连接成功。请关闭手机的个人热点，靠近车机后轻点「开始投屏」。')
    && !hotspotFail.includes('请改为手机连接车机热点') && !hotspotFail.includes('填写该热点的名称和密码'),
    '车机连手机热点：只说还没连上过，建议关掉个人热点、靠近车机后再点开始——不叫人自己去连车机热点、填名称和密码', hotspotFail.slice(0, 200));
  // 填错 Wi‑Fi、手机被踢下网络、车机跟着离开列表：失败那一行照样给可点的改 Wi‑Fi，不是灰的「开始投屏」；
  // 详情说手机连回原来的 Wi‑Fi 它就回来，不说重开投屏应用
  await load('preset=fail-wifi-gone');
  const goneDetail = await bText();
  check(goneDetail.includes('手机重新连接车机热点后，车机将重新出现') && !goneDetail.includes('重新打开投屏应用') && eq(await detailButtons(), ['修改车机热点']),
    'Wi‑Fi 不对、车机已离开列表：详情说它怎么回来，只给改 Wi‑Fi（重试不了）', JSON.stringify(await detailButtons()));
  await click(`#ios [data-act="back"]`, '回首页');
  const goneRow = await page.eval(`(() => { const s = [...document.querySelectorAll('#ios .content .home-row')].find((r) => r.querySelector('.hist-failed')); const b = s?.closest('.list')?.querySelector('.home-action');
    return JSON.stringify({ text: s?.querySelector('.s')?.innerText.trim(), button: b?.innerText.trim(), disabled: !!b?.disabled }); })()`);
  check(goneRow === JSON.stringify({ text: '保存的车机热点名称不匹配', button: '修改车机热点', disabled: false }), '首页那一行：车机不在列表里也给可点的「修改车机热点」', goneRow);
  await click(`#ios .home-action[data-act="open-wifi-settings"]`, '首页那一行的「修改车机热点」');
  check((await page.eval(`live.ui.sheet?.kind === 'wifi' && live.ui.sheet.key === 'easyconn.reverse|HU-0001'`)) === true, '点了弹出失败那一台的 Wi‑Fi 表单', await page.eval(`JSON.stringify(live.ui.sheet)`));
  // 存好时车机不在列表里：不空转，等它重新出现就自动开投，最多一分钟；到点说一句、之后它再出现不自动投；可以取消
  const headUnitRow = () => page.eval(`(() => { const s = document.querySelector('#ios .content .home-row[data-id*="192.168.43.77"]'); const b = s?.closest('.list')?.querySelector('.home-action');
    return JSON.stringify({ text: s?.querySelector('.s')?.innerText.trim() ?? null, button: b?.innerText.trim() ?? null }); })()`);
  const saveGoneWiFi = async () => {
    await typeWifi('name', '车机热点');
    await typeWifi('password', '87654321');
    await click(`#ios [data-act="wifi-save"]`, '「保存」');
  };
  await saveGoneWiFi();
  check((await page.eval(`live.snap.awaitedReceiver?.state === 'waiting' && !live.snap.session`)) === true && (await headUnitRow()) === JSON.stringify({ text: '正在等待车机重新出现', button: '取消' }),
    '存好时车机不在列表里：那一行转圈说「正在等待车机重新出现」，按钮「取消」', await headUnitRow());
  await page.eval(`(() => { live.setCarOnline('headunit', true); live.advance(800); live.emit(); })()`);
  await sleep(300);
  check((await page.eval(`live.snap.session?.peer.identity === 'HU-0001' && !live.snap.awaitedReceiver`)) === true, '它重新出现：自动开投那一台');
  await load('preset=fail-wifi-gone');
  await click(`#ios [data-act="back"]`, '回首页');
  await click(`#ios .home-action[data-act="open-wifi-settings"]`, '「修改车机热点」');
  await saveGoneWiFi();
  await page.eval(`live.advance(61000); live.emit();`);
  await sleep(300);
  check((await page.eval(`live.snap.awaitedReceiver?.state === 'timedOut'`)) === true && (await headUnitRow()) === JSON.stringify({ text: '车机未重新出现', button: '修改车机热点' }),
    '一分钟没等到：那一行说「车机未重新出现」，按钮回到改 Wi‑Fi', await headUnitRow());
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '进详情');
  check((await bText()).includes('等待一分钟后，车机仍未出现') && !(await bText()).includes('重新打开投屏应用'), '详情说等了一分钟、怎么办', (await bText()).slice(0, 200));
  await page.eval(`(() => { live.setCarOnline('headunit', true); live.advance(800); live.emit(); })()`);
  await sleep(300);
  check((await page.eval(`!live.snap.session && !live.snap.awaitedReceiver`)) === true, '到点之后它再出现：不自动投，让他自己点');
  await click(`#ios [data-act="back"]`, '回首页');
  check(JSON.parse(await headUnitRow()).button === '重试', '它回来了：失败之后已经改过 Wi‑Fi，那一行给「重试」，不再先要改 Wi‑Fi', await headUnitRow());
  await load('preset=fail-wifi-gone');
  await click(`#ios [data-act="back"]`, '回首页');
  await click(`#ios .home-action[data-act="open-wifi-settings"]`, '「修改车机热点」');
  await saveGoneWiFi();
  await click(`#ios .home-action[data-act="stop-waiting"]`, '「取消」');
  check((await page.eval(`!live.snap.awaitedReceiver && !live.snap.session`)) === true && (await headUnitRow()) === JSON.stringify({ text: '保存的车机热点名称不匹配', button: '修改车机热点' }),
    '取消：不等了，那一行回到失败的样子', await headUnitRow());
  check((await page.eval(`live.manualDisconnect?.kind ?? null`)) === 'cancel' && (await page.eval(`live.autoArmed`)) === false, '正等着的时候点「取消」算一次人工断开：十分钟之内不自动连');
  // 实车连上 2–3 秒车机就撤广播：投着、等车机重新出现时首页不出「正在搜索车机」和「手动连接」
  const searchBits = () => page.eval(`JSON.stringify({ searching: (document.querySelector('#ios .content')?.innerText ?? '').includes('正在搜索车机'), manual: !!document.querySelector('#ios .content [data-act="manual"]') })`);
  await load('preset=preview-home&speed=0');
  await page.eval(`(() => { live.setCarOnline('headunit', false); live.advance(800); live.ui.castStack = []; live.emit(); })()`);
  await sleep(300);
  check((await page.eval(`!!live.snap.session && live.snap.receivers.rows.length === 0`)) === true && (await searchBits()) === JSON.stringify({ searching: false, manual: false }),
    '投着时车机撤了广播：首页不冒出「正在搜索车机」和「手动连接」', await searchBits());
  await click(`#ios .content [data-act="stop"]`, '「停止投屏」');
  await page.eval(`(() => { live.advance(800); live.emit(); })()`);
  await sleep(300);
  check((await searchBits()) === JSON.stringify({ searching: true, manual: true }), '停了之后：照常「正在搜索车机」和「手动连接」', await searchBits());
  await load('preset=fail-wifi-gone&speed=0');
  await page.eval(`(() => { live.ui.castStack = []; live.store.wifis = { ...live.store.wifis, 'easyconn.reverse|HU-0001': { name: '车机热点', password: '87654321' } }; live.castWhenListed(live.snap.failedPeer); live.emit(); })()`);
  await sleep(300);
  check((await searchBits()) === JSON.stringify({ searching: false, manual: false }), '等车机重新出现时：不再多一块「正在搜索车机」', await searchBits());
  // ---------- 主标题旁「在找车机」的标记（= CastHome.lookingForCars + CastPresentation.showsSearchingInTitle） ----------
  // 「在找」是 App 在前台、没在投时一直都在的状态，不属于哪一台车机：清单空着、清单里有车机、上次用的那一台那一组在说话、
  // 上一次没成停下了，都转。不转：在连（含经蓝牙向车机要热点、请系统去连它的热点）、在投、正等某一台重新出现；没有本地网络
  // 权限、找车机出了错；没有证书；车机浏览器。只转圈、没有字，旁白念「正在搜索车机」。清单空着时那一句「正在搜索车机」
  // 自己不转圈（同一件事屏上只转一个圈），标题右边不转的时候它也不在
  const titleSearch = async (setup = null) => {
    if (setup) { await page.eval(`(() => { ${setup}; live.emit(); return 1; })()`); await sleep(300); }
    return JSON.parse(await page.eval(`JSON.stringify((() => { const m = document.querySelector('#ios .nav .title-searching'), row = document.querySelector('#ios .content .search-group');
      return { spins: !!m?.querySelector('svg.waves'), spoken: m?.getAttribute('aria-label') ?? null, words: (m?.innerText ?? '').trim(), line: row?.querySelector('.t')?.innerText.trim() ?? null,
        lineSpins: !!row?.querySelector('.spin') }; })())`));
  };
  const titleAt = async (hash, setup = null) => { await load(`preset=${hash}&speed=0`); await sleep(200); return titleSearch(setup); };
  const spinning = { spins: true, spoken: '正在搜索车机', words: '', line: null, lineSpins: false }, still = { spins: false, spoken: null, words: '', line: null, lineSpins: false };
  const looking = { empty: await titleAt('first'), listed: await titleAt('list'), lastCar: await titleAt('net-away'), failed: await titleAt('home-failure') };
  check(eq(looking, { empty: { ...spinning, line: '正在搜索车机' }, listed: spinning, lastCar: spinning, failed: spinning }),
    '主标题旁：在找就有那个标记（只有图形、没有字，旁白「正在搜索车机」）——清单空着、清单里有车机、上次用的那一台那一组在说话、上一次没成停下了都一样；清单空着时下面那一句「正在搜索车机」自己不带图形', JSON.stringify(looking));
  const busy = {
    connecting: await titleAt('connecting', `live.ui.castStack = []`), casting: await titleAt('home-casting'),
    askingOverBluetooth: await titleAt('ble-car-going'), awaited: await titleAt('fail-wifi-gone', `live.ui.castStack = []; live.store.wifis = { ...live.store.wifis, 'easyconn.reverse|HU-0001': { name: '车机热点', password: '87654321' } }; live.castWhenListed(live.snap.failedPeer)`),
  };
  await load('preset=net-away&speed=0');
  await page.eval(`(() => { live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); live.emit(); return 1; })()`);
  await soft(click(`#ios .content [data-act="join-cast"]`, '上次用的那一台的「开始投屏」'));
  busy.joining = await titleSearch();
  check(eq(busy, { connecting: still, casting: still, askingOverBluetooth: still, awaited: still, joining: still }),
    '主标题旁：在连（含经蓝牙向车机要热点、请系统去连它的热点）、在投、正等某一台重新出现时没有那个标记——那一台自己那一行在转圈；经蓝牙要热点时清单空着的那一句「正在搜索车机」也不留着', JSON.stringify(busy));
  const cannot = {
    denied: await titleAt('permission'), broken: await titleAt('first', `live.snap.receivers.issues = { 'easyconn.reverse': { kind: 'unavailable', text: 'x' } }`),
    noCertificate: await titleAt('cert-missing'), browser: await titleAt('browser-wifi-needed'),
  };
  check(eq(cannot, { denied: still, broken: still, noCertificate: still, browser: still }),
    '主标题旁：找不了、不用找的时候没有那个标记——没有本地网络权限、找车机出了错（那一句「正在搜索车机」也不留着）、没有证书、车机浏览器', JSON.stringify(cannot));
  // 标记紧跟在标题右边、同一行、对着字的中线。量的是露着的那一个标题：竖放是「投屏」两个大字，横放是收在导航栏那一行里的小标题
  const besideTitle = (textSelector) => page.eval(`JSON.stringify((() => {
    const text = document.querySelector('#ios ${textSelector}'), mark = text?.parentElement.querySelector('.title-searching');
    if (!text || !mark) return null;
    const range = document.createRange(); range.selectNodeContents(text);
    const t = range.getBoundingClientRect(), m = mark.getBoundingClientRect();
    return { shown: getComputedStyle(text).visibility === 'visible' && text.innerText.trim() === '投屏', gap: Math.round(m.left - t.right),
      sameLine: Math.abs((m.top + m.bottom) / 2 - (t.top + t.bottom) / 2) <= 2, markWide: Math.round(m.width), textHigh: Math.round(t.height) };
  })())`);
  const titleEnglish = (await titleAt('first&lang=en')).spoken;
  await load('preset=list&orient=landscape&speed=0');
  await sleep(200);
  const titleWide = JSON.parse(await besideTitle('.nav-row .nav-title-text'));
  const largeHidden = await page.eval(`getComputedStyle(document.querySelector('#ios .nav-large')).display`);
  check(titleEnglish === 'Searching for cars' && titleWide?.shown === true && titleWide.sameLine === true && titleWide.gap >= 3 && titleWide.gap <= 10 && titleWide.markWide <= 20 && largeHidden === 'none',
    '主标题旁的标记：英文旁白「Searching for cars」；横放时标题收在导航栏那一行里，标记紧跟在小标题右边、同一行', JSON.stringify([titleEnglish, titleWide, largeHidden]));
  // 竖放：紧跟在「投屏」两个大字右边、同一行、对着字的中线，大小和大字相称；导航栏那一行里的小标题（连同它带的那一个）不露
  await load('preset=list&speed=0');
  await sleep(200);
  const titleTall = JSON.parse(await besideTitle('.nav-large .nav-large-text'));
  const smallHidden = await page.eval(`getComputedStyle(document.querySelector('#ios .nav-row .nav-title')).visibility`);
  check(titleTall?.shown === true && titleTall.sameLine === true && titleTall.gap >= 5 && titleTall.gap <= 14 && titleTall.markWide >= 24 && titleTall.markWide <= titleTall.textHigh && smallHidden === 'hidden',
    '主标题旁的标记：竖放时紧跟在「投屏」两个大字右边、同一行、对着字的中线，不在导航栏右上角', JSON.stringify([titleTall, smallHidden]));
  // 图形：一个点向外扩散电波——中心一个点、三道错开的波纹，连续往外扩、越远越淡（不是转圈，也不是一格一格点亮）；
  // 一道波纹是点的左右两侧各一段弧（上下是空的），对着中心那个点；系统开着「减弱动态效果」时停着不动
  const markShape = () => page.eval(`JSON.stringify((() => {
    const svg = document.querySelector('#ios .nav-large .title-searching svg.waves');
    if (!svg) return null;
    const waves = [...svg.querySelectorAll('.wave')];
    const style = (w) => getComputedStyle(w);
    // 量画出来的样子（连同放大、转过的都算）：一道波纹比它高的宽（弧在左右两侧，不在上下），对着中心那个点
    const hub = svg.querySelector('circle.hub')?.getBoundingClientRect();
    const beside = (w) => { const b = w.getBoundingClientRect(); return !!hub && b.width > b.height * 1.2 && Math.abs(b.left + b.right - hub.left - hub.right) < 1 && Math.abs(b.top + b.bottom - hub.top - hub.bottom) < 1; };
    return { hub: svg.querySelectorAll('circle.hub').length, waves: waves.length, beside: waves.every(beside),
      shapes: [...new Set(waves.map((w) => [...w.children].map((c) => c.tagName).join('+')))].join(','), spinner: !!svg.closest('.title-searching').querySelector('.spin'),
      animations: [...new Set(waves.map((w) => style(w).animationName))].join('|'), seconds: [...new Set(waves.map((w) => style(w).animationDuration))].join('|'),
      timing: [...new Set(waves.map((w) => style(w).animationTimingFunction))].join('|'), delays: waves.map((w) => style(w).animationDelay.split(',')[0].trim()).join(' '),
      thin: waves.every((w) => [...w.children].every((c) => parseFloat(style(c).strokeWidth) <= 1.5 && style(c).vectorEffect === 'non-scaling-stroke')) };
  })())`);
  const markDrawn = JSON.parse(await markShape());
  check(eq(markDrawn, { hub: 1, waves: 3, beside: true, shapes: 'path+path', spinner: false, animations: 'ripple-out, ripple-fade', seconds: '1.8s, 1.8s', timing: 'linear, linear', delays: '0s -0.6s -1.2s', thin: true }),
    '主标题旁的标记：一个点、三道错开 0.6 秒的波纹（点的左右两侧各一段弧），匀速往外扩、同时淡出，一道走完 1.8 秒；线细、不跟着放大变粗；不是转圈', JSON.stringify(markDrawn));
  // 一道波走多久、几道、一侧张开多少度：原型和 App 是同一份数（App 的写在 HomeTitleLayout 里），改一边另一边不跟就红
  const layoutSource = readFileSync(join(root, 'Sources/Presentation/HomeTitleLayout.swift'), 'utf8');
  const layoutNumber = (name) => Number(layoutSource.match(new RegExp(`static let ${name}(?:: Double)? = ([0-9.]+)\\n`))?.[1]);
  const rippleNumbers = JSON.parse(await page.eval(`JSON.stringify((() => {
    const svg = document.querySelector('#ios .nav-large .title-searching svg.waves');
    return { period: svg ? parseFloat(getComputedStyle(svg).getPropertyValue('--ripple')) : null, count: svg ? svg.querySelectorAll('.wave').length : null, span: RIPPLE_ARC_SPAN };
  })())`));
  check(eq(rippleNumbers, { period: layoutNumber('ripplePeriod'), count: layoutNumber('rippleCount'), span: layoutNumber('rippleArcSpan') }) && rippleNumbers.period > 0,
    '主标题旁的标记：一道波走多久、几道、一侧张开多少度，原型和 App 是同一份数（HomeTitleLayout）',
    JSON.stringify([rippleNumbers, layoutNumber('ripplePeriod'), layoutNumber('rippleCount'), layoutNumber('rippleArcSpan')]));
  // 波纹怎么走照样式表里那两段关键帧：从半径的一半扩到 2.75 倍（半径 2 到 11）；深浅 0 → 14% 处 0.9 → 到头 0
  const rippleFrames = await page.eval(`JSON.stringify((() => {
    const rules = [...document.styleSheets].flatMap((sheet) => [...sheet.cssRules]).filter((r) => r.type === CSSRule.KEYFRAMES_RULE && r.name.startsWith('ripple-'));
    return Object.fromEntries(rules.map((r) => [r.name, [...r.cssRules].map((k) => k.keyText + ' ' + (k.style.transform || k.style.opacity)).join('; ')]));
  })())`);
  check(rippleFrames === JSON.stringify({ 'ripple-out': '0% scale(0.5); 100% scale(2.75)', 'ripple-fade': '0% 0; 14% 0.9; 100% 0' }),
    '主标题旁的标记：波纹从中心往外匀速扩（半径 2 到 11）、头一小段由淡到实、之后一路淡到没有（= HomeTitleLayout.ripple）', rippleFrames);
  await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }] });
  await sleep(200);
  const stillMark = await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .nav-large .title-searching svg .wave')].map((w) => { const st = getComputedStyle(w); return [st.animationName, Number(st.opacity), st.transform.replace(/matrix\\(([\\d.]+).*/, '$1')].join(' '); }))`);
  await page.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: '' }] });
  check(stillMark === JSON.stringify(['none 0.73 1.175', 'none 0.38 1.925', 'none 0.03 2.675']), '主标题旁的标记：系统开着「减弱动态效果」时不动，停在两道看得清的波纹上', stillMark);

  // ---------- 没连成之后 App 自己再试的那一段（= CastSnapshot.autoRetry、CastPresentation.autoRetryRow） ----------
  // 那一台自己那一行说此刻在干什么：转圈、「未能连接，5 秒后自动重试」、按钮「停止投屏」——不是叹号 + 原因 +「重试」。
  // 5 / 15 / 30 秒各试一次，三次都不成才停下；再试的那一遍是一次平常的投屏；停下之后收场那一份里记着试过三次
  const retryRound = await page.eval(`(() => {
    const p = new Proto(); p.applyPreset('retry-waiting');
    const say = () => (p.snap.session ? 'casting' : p.snap.autoRetry ? [p.snap.autoRetry.step.kind, p.snap.autoRetry.step.secondsLeft ?? '-', p.snap.autoRetry.retriesDone, p.snap.autoRetry.limit].join(' ') : 'stopped ' + (p.snap.lastEnding?.automaticRetries ?? '-') + ' ' + (p.snap.lastFailure?.reason ?? '-'));
    const seen = [];
    for (let t = 0; t <= 60000; t += 250) { const now = say(); if (now !== seen.at(-1)) seen.push(now); p.advance(250); }
    return seen;
  })()`);
  const countDown = (from, done) => Array.from({ length: from }, (_, i) => `waiting ${from - i} ${done} 3`);
  check(JSON.stringify(retryRound) === JSON.stringify([...countDown(5, 0), 'casting', ...countDown(15, 1), 'casting', ...countDown(30, 2), 'casting', 'stopped 3 receiverUnreachable']),
    '自动再试：隔 5 / 15 / 30 秒各试一次，秒数每秒跳，三次都不成才停下，收场那一份记着试过 3 次', JSON.stringify(retryRound).slice(0, 400));
  // 每一步那一行：等着、再试的那一遍、试完了
  const retryRows = await page.eval(`(() => {
    const zh = copyOf('zh'), en = copyOf('en'), p = new Proto(); p.applyPreset('retry-waiting');
    const line = (L = zh, lang = 'zh') => homeRowsB(p, L, lang).rows.map((x) => [x.title, x.text, x.state, x.action].join('｜'));
    const out = { waiting: line(), english: line(en, 'en') };
    p.advance(4000); out.oneSecond = [line()[0], line(en, 'en')[0]];
    p.advance(1100); out.retrying = line();
    p.advance(70000); out.over = line();
    return out;
  })()`);
  check(JSON.stringify(retryRows) === JSON.stringify({
    waiting: ['我的车｜未能连接，5 秒后自动重试｜busy｜stop'], english: ['我的车｜Couldn’t connect. Trying again in 5 seconds｜busy｜stop'],
    oneSecond: ['我的车｜未能连接，1 秒后自动重试｜busy｜stop', '我的车｜Couldn’t connect. Trying again in 1 second｜busy｜stop'],
    retrying: ['我的车｜正在连接｜busy｜stop'], over: ['我的车｜无法访问车机｜failed｜retry'] }),
    '自动再试：等着时那一行转圈、「未能连接，N 秒后自动重试」、「停止投屏」（英文单复数分开）；再试的那一遍和头一次同一句；试完了回到原因 +「重试」', JSON.stringify(retryRows));
  // 屏上：只有那一台自己那一行在转；主标题旁没有「在找」的标记，不出「正在搜索车机」「手动连接」「扫描整个网段」，蓝牙里听到了车机也不另摆一组
  const retryPage = () => page.eval(`JSON.stringify({ text: document.querySelector('#ios .content').innerText.trim().split(/\\n+/), spinsInRow: document.querySelectorAll('#ios .content .home-row .state-mark svg, #ios .content .home-row .state-mark .spin').length > 0 || !!document.querySelector('#ios .content .home-row .state-mark'),
    stop: document.querySelector('#ios .content .home-action')?.dataset.act ?? null, title: !!document.querySelector('#ios .title-searching'),
    groups: ['.search-group', '.scan-group', '[data-act="manual"]', '[data-act="ble-start"]', '[data-act="retry"]'].filter((q) => !!document.querySelector('#ios .content ' + q)) })`);
  await load('preset=retry-waiting&speed=0');
  check((await retryPage()) === JSON.stringify({ text: ['我的车', '未能连接，5 秒后自动重试', '停止投屏'], spinsInRow: true, stop: 'stop', title: false, groups: [] }),
    '自动再试 · 等着：屏上只有那一台——名字、「未能连接，5 秒后自动重试」、「停止投屏」；主标题旁没有「在找」的标记', await retryPage());
  await page.eval(`(() => { live.world.bt = 'allowed'; live.world.bleCar = 'family'; live.world.addresses = 'wifi'; live.refreshLocalAddresses(); live.emit(); return 1; })()`);
  await sleep(200);
  check((await retryPage()) === JSON.stringify({ text: ['我的车', '未能连接，5 秒后自动重试', '停止投屏'], spinsInRow: true, stop: 'stop', title: false, groups: [] }),
    '自动再试 · 等着：蓝牙里听到了车机也不另摆一组叫人「开始投屏」', await retryPage());
  // 到点了那一台不在清单里：补着那一行，「未能连接，正在搜索车机」；最多等 30 秒，等不到就停下（没再试过，不说试过几次）；
  // 等的时候它出现了就试（算一次）
  await load('preset=retry-searching&speed=0');
  check((await retryPage()) === JSON.stringify({ text: ['我的车', '未能连接，正在搜索车机', '停止投屏'], spinsInRow: true, stop: 'stop', title: false, groups: [] }),
    '自动再试 · 那一台不在清单里：「未能连接，正在搜索车机」、「停止投屏」；不另出「正在搜索车机」「手动连接」「扫描整个网段」', await retryPage());
  const retryAway = await page.eval(`(() => {
    const out = {}, say = (p) => (p.snap.session ? 'casting' : p.snap.autoRetry ? p.snap.autoRetry.step.kind + ' ' + p.snap.autoRetry.retriesDone : 'stopped ' + (p.snap.lastEnding?.automaticRetries ?? '-'));
    let p = new Proto(); p.applyPreset('retry-searching'); out.before = say(p); p.advance(25000); out.stillWaiting = say(p); p.advance(6000); out.gaveUp = say(p);
    p = new Proto(); p.applyPreset('retry-searching'); p.advance(10000); p.setCarOnline('headunit', true); p.advance(400); out.back = say(p); p.advance(3000); out.next = say(p);
    return out;
  })()`);
  check(JSON.stringify(retryAway) === JSON.stringify({ before: 'searchingForCar 0', stillWaiting: 'searchingForCar 0', gaveUp: 'stopped 0', back: 'casting', next: 'waiting 1' }),
    '自动再试 · 那一台不在清单里：最多等 30 秒，等不到就停下；等的时候它出现了就试，算一次', JSON.stringify(retryAway));
  // 点了「停止投屏」这一段到此为止：回到原因 +「重试」，之后不再自己试；主标题旁的标记又在了（照样在找）
  await load('preset=retry-waiting&speed=0');
  await click(`#ios .content .home-action[data-act="stop"]`, '等着自动重试时的「停止投屏」');
  const retryStopped = JSON.parse(await retryPage());
  const staysStopped = await page.eval(`(() => { live.advance(60000); live.emit(); return [!!live.snap.autoRetry, !!live.snap.session, live.snap.lastFailure?.reason ?? null].join(' '); })()`);
  check(eq(retryStopped.text, ['我的车', '无法访问车机', '重试']) && retryStopped.title === true && staysStopped === 'false false receiverUnreachable',
    '自动再试：点了「停止投屏」到此为止——回到原因 +「重试」，一分钟过去也不再自己试', JSON.stringify([retryStopped, staysStopped]));
  // 详情：顶上和首页那一行同一句、同一个按钮，说明只说刚才为什么没成，不给「重试」和改车机热点；试完了说明先说试过几次
  await load('preset=retry-waiting&speed=0');
  await click(`#ios .content .home-row`, '等着自动重试的那一行');
  await sleep(300);
  const retryDetail = await page.eval(`JSON.stringify({ head: document.querySelector('#ios .content .detail-head')?.innerText.trim().split(/\\n+/), buttons: [...document.querySelectorAll('#ios .content .detail-head ~ .btn-row')].map((b) => b.innerText.trim()) })`);
  check(retryDetail === JSON.stringify({ head: ['未能连接，5 秒后自动重试', '无法访问车机。'], buttons: ['停止投屏'] }),
    '自动再试 · 详情：顶上同一句，说明是刚才为什么没成，按钮只有「停止投屏」', retryDetail);
  await load('preset=retry-exhausted&speed=0');
  const retryOver = await page.eval(`JSON.stringify({ head: document.querySelector('#ios .content .detail-head')?.innerText.trim().split(/\\n+/), buttons: [...document.querySelectorAll('#ios .content .detail-head ~ .btn-row')].map((b) => b.innerText.trim()), tried: live.snap.lastEnding?.automaticRetries })`);
  check(retryOver === JSON.stringify({ head: ['无法访问车机', '已自动重试 3 次。', '请确认车机上的投屏应用已打开，然后重试。'], buttons: ['重试'], tried: 3 }),
    '自动再试 · 试完了：详情的说明先说「已自动重试 3 次。」，再说下一步；按钮回到「重试」', retryOver);
  await load('preset=retry-exhausted&speed=0&lang=en');
  const retryOverEnglish = await page.eval(`document.querySelector('#ios .content .detail-head')?.innerText.trim().split(/\\n+/)[1] ?? null`);
  check(retryOverEnglish === 'Tried again automatically 3 times.', '自动再试 · 试完了：英文「Tried again automatically 3 times.」', String(retryOverEnglish));
  // 再试也没用的那几种（车机拒绝、没激活、证书、热点对不上……）当场停下，不进这一段；车机浏览器、手填的地址也不试
  const retryNot = await page.eval(`(() => {
    const out = {};
    for (const preset of ['fail-reject', 'fail-notactivated', 'fail-format', 'fail-content']) { const p = new Proto(); p.applyPreset(preset); p.cast(p.snap.receivers.rows[0] ?? { peer: p.snap.failedPeer }); p.advance(6000); out[preset] = [!!p.snap.autoRetry, p.snap.lastFailure?.reason ?? null].join(' '); }
    return out;
  })()`);
  check(Object.values(retryNot).every((v) => v.startsWith('false ')) && Object.keys(retryNot).length === 4, '自动再试：再试也没用的那几种原因当场停下，不自己再试', JSON.stringify(retryNot));
  // 车机的名字是网络上报来的：换行、控制字符不进界面；两台同名时没在投的那几行在那一句后面带上地址
  await load('preset=list&speed=0');
  await page.eval(`(() => {
    live.world.cars.headunit.name = '我的车'; live.world.cars.family.name = '我的车\\n\\u0007'; live.world.cars.family.online = true;
    live.startDiscovery(); live.advance(1500); live.ui.castStack = []; live.emit();
  })()`);
  await sleep(300);
  const sameNames = await page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content .home-row')].map((r) => [r.querySelector('.t').innerText.trim(), r.querySelector('.s').innerText.trim()]))`);
  check(sameNames === JSON.stringify([['我的车', '未在投屏 · 192.168.43.77'], ['我的车', '未在投屏 · 192.168.43.90']]),
    '两台同名：名字里的换行和控制字符不显示，没在投的那几行带上地址分得出来', sameNames);
  // 最大的几档辅助字号（dt ≥ 1.6，= App 的 isAccessibilitySize）：那一行的名字和那一句放开、不截断（= CastStatusLabel；摆法在上面
  // 「辅助字号下首页那一行」里量）；Wi‑Fi 表单标题在上、输入框在下
  await load('preset=wifi-per-car&speed=0&dt=2.2');
  const axLook = await page.eval(`(() => { const s = document.querySelector('#ios .content .home-row .s'), cs = getComputedStyle(s); return JSON.stringify({ ax: document.querySelector('#ios').classList.contains('ax'), clamp: cs.webkitLineClamp, wraps: cs.whiteSpace === 'normal', cut: s.scrollHeight > s.clientHeight + 1 || s.scrollWidth > s.clientWidth + 1 }); })()`);
  check(axLook === JSON.stringify({ ax: true, clamp: 'none', wraps: true, cut: false }), '最大字号：首页那一行的那一句放开折行，不截断（不限三行）', axLook);
  await click(`#ios .content .home-action[data-act="open-wifi-settings"]`, '最大字号下点「设置车机热点」');
  const stacked = await page.eval(`(() => { const row = document.querySelector('#ios [data-wifi="password"]').closest('.field-row'); const t = row.querySelector('.t').getBoundingClientRect(), f = row.querySelector('.field').getBoundingClientRect(); return JSON.stringify({ below: f.top >= t.bottom - 1, width: Math.round(f.width) }); })()`);
  check(JSON.parse(stacked).below && JSON.parse(stacked).width > 200, '最大字号：Wi‑Fi 表单标题在上、输入框在下，输入框够宽', stacked);
  // 按车机各记各的：没记过的那一台「开始投屏」换成设 Wi‑Fi，不拿别的车机的去试；
  // 表单标题带车名、名称空着，存好直接开始投那一台；详情「车载界面」里有这台的 Wi‑Fi 一行
  await load('preset=wifi-per-car&speed=0');
  const homeActions = () => page.eval(`[...document.querySelectorAll('#ios .content .home-action')].map((b) => b.innerText.trim())`);
  check(eq(await homeActions(), ['设置车机热点', '开始投屏']) && (await bText()).includes('尚未设置车机热点'),
    '按车机记 Wi‑Fi：只有没记过的那一台换成设 Wi‑Fi', JSON.stringify(await homeActions()));
  await click(`#ios .content .home-action[data-act="open-wifi-settings"]`, '「家里的车」的「设置车机热点」');
  const perCarSheet = await page.eval(`JSON.stringify({ title: document.querySelector('#ios .sheet .nav-title')?.innerText.trim(), name: document.querySelector('#ios [data-wifi="name"]')?.value })`);
  check(perCarSheet === JSON.stringify({ title: '“家里的车”的热点', name: '' }), '表单标题带车名、名称空着（不拿「我的车」记着的）', perCarSheet);
  // 存好就接着投这一台时，右上角的按钮写「保存并投屏」（= WiFiSection.saveTitle）；只是存的写「保存」
  const saveTitle = () => page.eval(`document.querySelector('#ios [data-act="wifi-save"]')?.innerText.trim() ?? ''`);
  check((await saveTitle()) === '保存并投屏', '从首页那一行点进来设车机热点：右上角写「保存并投屏」', await saveTitle());
  await typeWifi('name', '车机热点');
  await typeWifi('password', '12345678');
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  check((await page.eval(`live.snap.session?.peer.identity === 'HU-0002' && live.store.wifis['easyconn.reverse|HU-0002']?.name === '车机热点' && live.store.wifis['easyconn.reverse|HU-0001']?.name === 'Home-5G'`)) === true,
    '存好直接开始投「家里的车」；两台各记各的', await page.eval(`JSON.stringify(Object.keys(live.store.wifis ?? {}))`));
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '点「我的车」那一行进详情');
  const carWiFiRow = await page.eval(`document.querySelector('#ios [data-act="open-wifi"]')?.innerText.trim() ?? ''`);
  await click(`#ios [data-act="open-wifi"]`, '详情「车载界面」里的「车机热点」那一行');
  check((await saveTitle()) === '保存', '从详情「车载界面」里点进来改车机热点（只是存）：右上角写「保存」', await saveTitle());
  await click(`#ios [data-act="sheet-cancel"]`, '「取消」');
  check(carWiFiRow.includes('车机热点') && carWiFiRow.includes('Home-5G'), '详情「车载界面」里有这台的「车机热点」一行，写它记着的名称', carWiFiRow);
  // 被按住、再出现也不自动连的那一台（= CastSnapshot.autoConnectHolds；只在内存里，回到前台、App 重开就放开）：那一行说为什么。
  // 名称不对给「修改车机热点」，存好就投它、按住的放开；没激活给「开始投屏」，点了就放开
  const heldLook = () => page.eval(`JSON.stringify({ line: document.querySelector('#ios .content .home-row .s')?.innerText.trim(), button: document.querySelector('#ios .content .home-action')?.innerText.trim() })`);
  await load('preset=held-wifi-name&speed=0');
  const heldName = await heldLook();
  check(heldName === JSON.stringify({ line: '上次热点名称不匹配，未自动连接', button: '修改车机热点' }), '按住（名称不对）：那一行说为什么，按钮给改 Wi‑Fi', heldName);
  await click(`#ios .content .home-action[data-act="open-wifi-settings"]`, '「修改车机热点」');
  await typeWifi('name', '车机热点');
  await typeWifi('password', '12345678');
  await click(`#ios [data-act="wifi-save"]`, '「保存」');
  check((await page.eval(`!!live.snap.session && Object.keys(live.snap.autoConnectHolds).length === 0`)) === true,
    '按住（名称不对）：存好就投它，按住的放开', await page.eval(`JSON.stringify(live.snap.autoConnectHolds)`));
  // 车机那边自己停的那一台（亿连 0x106F0；= CastPresentation.stoppedByReceiver）：不是失败、没有失败卡；
  // 首页那一行直说「车机已停止投屏」、不画成红的，按钮照旧「开始投屏」；之后不自动连回去，它下线又出现也不连；详情顶上同一句、
  // 下面说明不会自己连回去；用户再点「开始投屏」就投、那一句也没了
  await load('preset=car-asked-stop&speed=0');
  const stoppedRow = () => page.eval(`(() => { const r = document.querySelector('#ios .content .home-row'); if (!r) return null; const a = r.closest('.group')?.querySelector('.home-action');
    return { line: r.querySelector('.s')?.innerText.trim(), red: !!r.querySelector('.hist-failed, .state-failed') || r.classList.contains('failed'), button: a?.innerText.trim() ?? null, disabled: !!a?.disabled,
      casting: !!live.snap.session, failure: live.snap.lastFailure?.reason ?? null, cause: live.snap.lastEnding?.cause ?? null, failedCard: !!document.querySelector('#ios .content .fail-card, #ios .content .failure') }; })()`);
  let stopped = await stoppedRow();
  check(!!stopped && stopped.line === '车机已停止投屏' && stopped.button === '开始投屏' && stopped.disabled === false && stopped.casting === false && stopped.failure === null
    && stopped.cause === 'receiverAskedToStop' && stopped.red === false && stopped.failedCard === false,
    '车机那边自己停的：首页那一行说「车机已停止投屏」，不是失败（不红、没有失败卡），按钮照旧「开始投屏」', JSON.stringify(stopped));
  await page.eval(`(() => { live.setCarOnline('headunit', false); live.advance(2000); live.setCarOnline('headunit', true); live.startDiscovery(); live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  stopped = await stoppedRow();
  check(!!stopped && stopped.casting === false && stopped.line === '车机已停止投屏' && (await page.eval(`live.autoConnects('easyconn.reverse|HU-0001')`)) === true,
    '车机那边自己停的：它下线又出现也不自动连回去（「自动连接」开着），那一句还在', JSON.stringify(stopped));
  await click(`#ios .content .home-row`, '点车机自己停的那一行进详情');
  const stoppedDetail = await page.eval(`JSON.stringify({ line: document.querySelector('#ios .content .detail-head .t')?.innerText.trim(), why: document.querySelector('#ios .content .detail-head .s')?.innerText.trim() ?? null,
    button: document.querySelector('#ios .content .detail-head ~ .btn-row')?.innerText.trim() ?? null })`);
  check(stoppedDetail === JSON.stringify({ line: '车机已停止投屏', why: '投屏已在车机上停止，十分钟内不会自动连接；再次打开 CastLink 后恢复。需要投屏时，轻点「开始投屏」。', button: '开始投屏' }),
    '车机那边自己停的：详情顶上同一句，下面说明十分钟内不会自动连接、再次打开 App 就恢复、要投再点「开始投屏」', stoppedDetail);
  await click(`#ios .content .detail-head ~ [data-act="cast-pick"]`, '详情里的「开始投屏」');
  check((await page.eval(`!!live.snap.session && live.manualDisconnect === null && live.snap.lastEnding === null`)) === true, '用户再点「开始投屏」：就投，不再按着，那一句也没了');
  await load('preset=car-asked-stop&lang=en&speed=0');
  check((await stoppedRow())?.line === 'The car stopped casting', '英文那一句', JSON.stringify(await stoppedRow()));
  // 详情顶上和首页同一句、同一个按钮，下面一句照失败卡里同一种原因的建议（= castDetail；建议拿文案表里那一句比，不写死）
  const heldDetail = (reason) => page.eval(`JSON.stringify({ line: document.querySelector('#ios .content .detail-head .t')?.innerText.trim(), why: document.querySelector('#ios .content .detail-head .s')?.innerText.trim() === copyOf('zh').reason.${reason}[1], button: document.querySelector('#ios .content .btn-row')?.innerText.trim() })`);
  await load('preset=held-wifi-name&speed=0');
  await click(`#ios .content .home-row`, '点被按住的那一行进详情（名称不对）');
  const heldNameDetail = await heldDetail('wifiNameMismatch');
  check(heldNameDetail === JSON.stringify({ line: '上次热点名称不匹配，未自动连接', why: true, button: '修改车机热点' }), '按住（名称不对）的详情：同一句、同一个按钮，下面是这一种原因的建议', heldNameDetail);
  // 名称不对被按住之后，存着的 Wi‑Fi 又没了（忽略过、钥匙串读不出）：首页和详情一样先说要填（= requiringWiFi）
  await load('preset=held-wifi-name&speed=0');
  await page.eval(`(() => { live.store.wifis = {}; live.emit(); })()`);
  await sleep(300);
  const heldBare = await heldLook();
  check(heldBare === JSON.stringify({ line: '尚未设置车机热点', button: '设置车机热点' }), '按住（名称不对）而这一台没存 Wi‑Fi：首页先说要填，不说「名称不一致」', heldBare);
  await load('preset=held-not-activated&speed=0');
  const heldActivation = await heldLook();
  check(heldActivation === JSON.stringify({ line: '上次投屏应用未激活，未自动连接', button: '开始投屏' }), '按住（没激活）：那一行说为什么，按钮是「开始投屏」', heldActivation);
  await click(`#ios .content .home-action[data-act="cast-pick"]`, '「开始投屏」');
  check((await page.eval(`!!live.snap.session && Object.keys(live.snap.autoConnectHolds).length === 0`)) === true,
    '按住（没激活）：点了「开始投屏」就投、按住的放开', await page.eval(`JSON.stringify(live.snap.autoConnectHolds)`));
  await load('preset=held-not-activated&speed=0');
  await click(`#ios .content .home-row`, '点被按住的那一行进详情（没激活）');
  const heldActivationDetail = await heldDetail('receiverNotActivated');
  check(heldActivationDetail === JSON.stringify({ line: '上次投屏应用未激活，未自动连接', why: true, button: '开始投屏' }), '按住（没激活）的详情：同一句、同一个按钮，下面是这一种原因的建议', heldActivationDetail);
  // ---------- MFi 证书 ----------
  // 界面上的三处：设置里那一组、首页顶上那一组、「关于」那一行（= Sources/Presentation/CertificatePresentation.swift）
  const certLook = async () => JSON.parse(await page.eval(`JSON.stringify((() => {
    const q = (sel) => document.querySelector('#ios-main ' + sel)?.innerText.trim() ?? null;
    const all = (sel) => [...document.querySelectorAll('#ios-main ' + sel)].map((e) => e.innerText.trim());
    return {
      state: q('[data-cert="state"]'), warns: !!document.querySelector('#ios-main [data-cert="state"].warn'), detail: q('.cert-group .row .s'), buttons: all('.cert-group .btn-row'),
      reading: q('[data-cert="reading"]'), progress: q('[data-cert="progress"]'), problem: q('[data-cert="problem"]'), footer: q('.cert-group .gf'), about: q('[data-cert="about"]'),
      disabled: all('.cert-group button[disabled], .cert-issue button[disabled]'),
      issue: document.querySelector('#ios-main .cert-issue') ? { title: q('.cert-issue .row .t'), message: q('.cert-issue .row .s'), button: q('.cert-issue .b-button'), footer: q('.cert-issue .gf') } : null,
      cars: document.querySelectorAll('#ios-main .home-row').length, page: document.querySelector('#ios-main').innerText,
    };
  })())`));
  const certName = await page.eval(`TERMS.zh.certificate`);
  // ① 快照里那一项是空的（这件事没接上的环境）：首页、设置、「关于」一处都不多出来
  await load('preset=list&speed=0');
  const certOffHome = await certLook();
  await click(`#ios [data-act="tab"][data-id="settings"]`, '去设置（没接 MFi 证书这件事）');
  const certOffSettings = await certLook();
  check((await page.eval(`live.snap.accessoryIdentity`)) === null && certOffHome.issue === null && certOffHome.cars > 0 && !certOffHome.page.includes(certName)
    && certOffSettings.state === null && certOffSettings.about === null && certOffSettings.buttons.length === 0 && !certOffSettings.page.includes(certName),
    'MFi 证书：快照里那一项是空的时，首页、设置、「关于」一处都不多出来', JSON.stringify([certOffHome.issue, certOffSettings.state, certOffSettings.about]));
  // 安装包里带着证书、用得了：设置里没有那一组，「关于」里也没有那一行，整页没有「证书」两个字；
  // 首页照常
  await load('preset=cert-bundled&speed=0');
  const certBundled = await certLook();
  const aboutRows = await page.eval(`[...document.querySelectorAll('#ios-main .about-group .row .t')].map((e) => e.innerText.trim())`);
  check(certBundled.state === null && certBundled.buttons.length === 0 && certBundled.about === null && !certBundled.page.includes(certName.trim()) && eq(aboutRows, ['版本', '开源许可', '源代码']),
    'MFi 证书：安装包里带着的，设置里不出现那一组，「关于」里也没有那一行（只有版本、开源许可和源代码），整页不提证书', JSON.stringify([certBundled.state, certBundled.about, aboutRows]));
  // 「关于」里的「源代码」一行（= CastPresentation.repositoryLink + RepositoryLinkRow）：最后一行，值是不带协议头的地址，行尾一个箭头；
  // 整行是个链接，打开的是完整地址、不在这一页里开（App 里交给系统浏览器），旁白念标题和整个地址、提示「在浏览器中打开」；
  // 标题不截、只占一行（地址放不下时截中间，仓库名那一段留着）；投着的时候照样点得了
  const repoLink = () => page.eval(`JSON.stringify((() => { const rows = [...document.querySelectorAll('#ios-main .about-group .row')], a = rows.at(-1), t = a?.querySelector('.t'), tail = a?.querySelector('.repo-tail');
    return a ? { tag: a.tagName, title: t?.innerText.trim() ?? null, titleCut: t ? t.scrollWidth > t.clientWidth + 1 : null, value: a.querySelector('.repo-address')?.textContent.trim() ?? null,
      tailCut: tail ? tail.scrollWidth > tail.clientWidth + 1 : null, oneLine: Math.round(a.getBoundingClientRect().height) === Math.round(rows[0].getBoundingClientRect().height),
      href: a.getAttribute('href'), target: a.getAttribute('target'), spoken: a.getAttribute('aria-label'), hint: a.getAttribute('aria-description'), arrow: !!a.querySelector('.trail svg'), disabled: a.hasAttribute('disabled') } : null; })())`);
  const repoZh = { tag: 'A', title: '源代码', titleCut: false, value: 'github.com/nononc/castlink', tailCut: false, oneLine: true, href: 'https://github.com/nononc/castlink', target: '_blank',
    spoken: '源代码，github.com/nononc/castlink', hint: '在浏览器中打开', arrow: true, disabled: false };
  check((await repoLink()) === JSON.stringify(repoZh), '设置「关于」最后一行「源代码」：值是不带协议头的仓库地址，标题不截、只占一行；整行是链接、打开完整地址，旁白念标题和整个地址、提示「在浏览器中打开」', await repoLink());
  await load('preset=streaming&speed=0');
  await click(`#ios .tab[data-act="tab"][data-id="settings"]`, '设置标签（正投着）');
  const repoCasting = await repoLink();
  await load('preset=settings&lang=en&speed=0');
  check(repoCasting === JSON.stringify(repoZh) && (await repoLink()) === JSON.stringify({ ...repoZh, title: 'Source Code', spoken: 'Source Code, github.com/nononc/castlink', hint: 'Opens in browser' }),
    '「源代码」那一行投着的时候照样点得了；英文是「Source Code」、提示「Opens in browser」，地址不变', JSON.stringify([repoCasting, await repoLink()]));
  await load('preset=cert-bundled&speed=0');
  await click(`#ios [data-act="tab"][data-id="cast"]`, '回首页（带着证书的包）');
  const certBundledHome = await certLook();
  check(certBundledHome.issue === null && certBundledHome.cars > 0, 'MFi 证书：带着证书的包首页照常列车机');
  // 安装包里带着的那一份用不了（包坏了）：这种包不看导入的那一套，组合根不给导入的口子——不许叫用户去导入。
  // 首页说缺少可用的证书、请确认装的版本（就是投屏因为没有证书失败时的那两句），没有按钮，车机照样不列；设置里没有那一组，「关于」写「不可用」
  await load('preset=cert-broken-bundle&speed=0');
  const certBroken = await certLook();
  const importWord = await page.eval(`TERMS.zh.importing`);
  check(JSON.stringify(certBroken.issue) === JSON.stringify({ title: '缺少可用的 MFi 证书', message: '请确认安装的版本包含 MFi 证书。', button: null, footer: null }) && certBroken.cars === 0
    && !certBroken.page.includes(importWord) && certBroken.issue.message === (await page.eval(`copyOf('zh').reason.identityMissing[1]`)),
    'MFi 证书：包里带着的那一份用不了时，首页不叫用户去导入，说缺少可用的证书', JSON.stringify(certBroken.issue));
  await load('preset=cert-broken-bundle-settings&speed=0');
  const certBrokenSettings = await certLook();
  check(certBrokenSettings.state === null && certBrokenSettings.buttons.length === 0 && certBrokenSettings.about === '不可用' && !certBrokenSettings.page.includes(importWord),
    'MFi 证书：包里带着的那一份用不了时，设置里没有那一组，「关于」写「不可用」', JSON.stringify([certBrokenSettings.state, certBrokenSettings.about]));
  // 没带、也没导入：首页只说这一件事（车机不列、不转圈、不给手动连接），按钮直接打开文件选择；设置里那一组
  await load('preset=cert-missing&speed=0');
  const certMissingHome = await certLook();
  check(JSON.stringify(certMissingHome.issue) === JSON.stringify({ title: '尚未导入 MFi 证书', message: '导入后才能投屏。', button: '导入 MFi 证书', footer: '请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。' }) && certMissingHome.cars === 0
    && (await page.eval(`live.snap.receivers.rows.length`)) > 0 && !certMissingHome.page.includes('正在搜索') && !certMissingHome.page.includes('手动连接'),
    'MFi 证书：没有证书时首页只说这一件事，车机找到了也不列', JSON.stringify(certMissingHome.issue) + ' cars=' + certMissingHome.cars);
  await load('preset=cert-missing-settings&speed=0');
  const certMissing = await certLook();
  check(certMissing.state === '未导入' && !certMissing.warns && certMissing.detail === null && JSON.stringify(certMissing.buttons) === JSON.stringify(['导入 MFi 证书'])
    && certMissing.footer === '此版本未包含 MFi 证书，导入后才能投屏。请选择 MFi 证书的证书链和私钥两个文件，或包含两者的 zip、tar 压缩包。证书仅保存在本机。' && certMissing.about === '未导入',
    'MFi 证书：没导入时设置里一行状态「未导入」、一个「导入 MFi 证书」，页脚说要选什么', JSON.stringify(certMissing));
  // 首页的按钮直接打开文件选择：要选什么在那一组下面说，和设置里页脚是同一句
  check(certMissingHome.issue?.footer === (await page.eval(`copyOf('zh').b.cert.whatToChoose`)) && certMissing.footer.includes(certMissingHome.issue.footer),
    'MFi 证书：首页那一组下面说要选什么，和设置里页脚是同一句', JSON.stringify([certMissingHome.issue?.footer, certMissing.footer]));
  check((await inFirstScreen('.cert-group .btn-row')) === true, 'MFi 证书：这个场景画完，「导入 MFi 证书」不用滚就点得到', String(await inFirstScreen('.cert-group .btn-row')));
  // ④ 一个个选：先选证书链，说已经选了哪样、还差哪样；再选私钥，两样齐了当场存，状态变成「已导入」
  const pickFiles = async (ids, what) => {
    await click(`#ios .cert-group [data-act="cert-choose"], #ios .cert-issue [data-act="cert-choose"]`, `打开文件选择（${what}）`);
    for (const id of ids) await click(`#ios .sheet [data-act="cert-pick"][data-id="${id}"]`, `勾「${id}」`);
    await click(`#ios .sheet [data-act="cert-open"]`, '「打开」');
  };
  await pickFiles(['chain'], '先选证书链');
  const certChain = await certLook();
  check(certChain.progress === '已选择：证书链；尚缺：私钥' && certChain.problem === null && certChain.state === '未导入', 'MFi 证书：一个个选时说已经选了哪样、还差哪样', JSON.stringify([certChain.progress, certChain.problem]));
  const fileLabels = await page.eval(`Object.values(copyOf('zh').b.cert.picker.files)`);
  check(!fileLabels.some((name) => certChain.page.includes(name)), 'MFi 证书：App 的界面上不出现用户选的文件的名字', fileLabels.filter((name) => certChain.page.includes(name)).join('、'));
  await pickFiles(['key'], '再选私钥');
  const certStored = await certLook();
  check(certStored.state === '已导入' && certStored.detail === '有效期至 2027年5月1日' && certStored.progress === null && certStored.problem === null
    && JSON.stringify(certStored.buttons) === JSON.stringify(['更换 MFi 证书', '移除 MFi 证书']) && certStored.footer === '证书仅保存在本机。更换手机或重新安装后，可能需重新导入。' && certStored.about === '已导入',
    'MFi 证书：两样齐了当场存，状态「已导入」和有效期，给「更换」「移除」', JSON.stringify(certStored));
  // 一个压缩包（里面还有别的文件也一样）：一次到位；认不出的文件和认得出的一起选，不当成错
  await load('preset=cert-missing-settings&speed=0');
  await pickFiles(['zip', 'other'], '一个 zip 加一个无关文件');
  const certZip = await certLook();
  check(certZip.state === '已导入' && certZip.problem === null, 'MFi 证书：选一个压缩包一次到位；一起选进来的无关文件不要、也不说成错', JSON.stringify([certZip.state, certZip.problem]));
  await load('preset=cert-missing-settings&speed=0');
  await pickFiles(['other'], '只选了无关文件');
  const certNothing = await certLook();
  check(certNothing.problem === '所选文件中未找到 MFi 证书，请重新选择。' && certNothing.progress === null && certNothing.state === '未导入', 'MFi 证书：这一次选的一个都认不出，才说一句', JSON.stringify([certNothing.problem, certNothing.progress]));
  // 证书链和私钥不是一套：说哪里不对、能怎么办，什么都不存；换一把对的私钥（后选的顶掉先选的）就成
  await load('preset=cert-missing-settings&speed=0');
  await pickFiles(['chain', 'otherKey'], '证书链和另一套的私钥');
  const certMismatch = await certLook();
  check(certMismatch.problem === '证书链与私钥不匹配，请确认两者属于同一套。' && certMismatch.progress === null && certMismatch.state === '未导入' && (await page.eval(`live.world.identity`)) === 'missing',
    'MFi 证书：不是一套时说一句，什么都不存', JSON.stringify([certMismatch.problem, certMismatch.state]));
  await pickFiles(['key'], '换成对的私钥');
  check((await certLook()).state === '已导入', 'MFi 证书：换一把对的私钥就导入成了');
  // 读文件的那一段（云盘上没下载的可能现去下载，多久没准）：说一句「正在读取所选文件」，按钮留在原处、点不了；
  // 先前选好的照样写着；到了时限说读不出的那一句，按钮又点得了。读着的时候离开这一页：不再说，也不等它
  await load('preset=cert-reading&speed=0');
  const certReadingLook = await certLook();
  check(certReadingLook.reading === '正在读取所选文件' && certReadingLook.progress === '已选择：证书链；尚缺：私钥' && certReadingLook.problem === null
    && JSON.stringify(certReadingLook.disabled) === JSON.stringify(['导入 MFi 证书']) && JSON.stringify(certReadingLook.buttons) === JSON.stringify(['导入 MFi 证书']),
    'MFi 证书：读着文件时说一句，按钮留在原处、点不了，先前选好的照样写着', JSON.stringify(certReadingLook));
  await load('preset=cert-reading-home&speed=0');
  const certReadingHome = await certLook();
  check(certReadingHome.reading === '正在读取所选文件' && JSON.stringify(certReadingHome.disabled) === JSON.stringify(['导入 MFi 证书']) && certReadingHome.cars === 0, 'MFi 证书：首页那一组读着文件时同一句、按钮点不了', JSON.stringify(certReadingHome));
  await load('preset=cert-one-chosen-settings&speed=0');
  await pickFiles(['cloud'], '云盘上没下载的文件');
  const certCloud = await certLook();
  check(certCloud.reading === '正在读取所选文件' && certCloud.disabled.length === 1 && certCloud.problem === null, 'MFi 证书：选了云盘上没下载的文件，读着的时候说一句', JSON.stringify(certCloud));
  await page.eval(`(() => { live.advance(${10000 + 50}); live.emit(); })()`);
  await sleep(300);
  const certCloudLate = await certLook();
  check(certCloudLate.reading === null && certCloudLate.problem === '无法读取所选文件，请确认文件已下载到本机后重新选择。' && certCloudLate.disabled.length === 0 && certCloudLate.progress === '已选择：证书链；尚缺：私钥',
    'MFi 证书：读到了时限，说读不出的那一句，按钮又点得了，先前选的还在', JSON.stringify(certCloudLate));
  await pickFiles(['cloud'], '再选一次云盘上的文件');
  await click(`#ios [data-act="tab"][data-id="cast"]`, '读着的时候去首页');
  await page.eval(`(() => { live.advance(${10000 + 50}); live.emit(); })()`);
  await sleep(300);
  const certCloudLeft = await certLook();
  check(certCloudLeft.reading === null && certCloudLeft.problem === null && certCloudLeft.progress === null && certCloudLeft.disabled.length === 0,
    'MFi 证书：读着的时候离开那一页，不再说正在读取，晚到的结果也不作数', JSON.stringify([certCloudLeft.reading, certCloudLeft.problem, certCloudLeft.progress]));
  // 在文件选择里点取消、离开这一页：先前选的那一样丢掉
  await load('preset=cert-one-chosen-settings&speed=0');
  check((await certLook()).progress === '已选择：证书链；尚缺：私钥', 'MFi 证书：「选了证书链」那个场景');
  await click(`#ios .cert-group [data-act="cert-choose"]`, '再打开文件选择');
  await click(`#ios .sheet [data-act="sheet-cancel"]`, '在文件选择里点「取消」');
  check((await certLook()).progress === null && (await page.eval(`live.certDraft`)) === null, 'MFi 证书：在文件选择里点取消，先前选的那一样也丢掉');
  await load('preset=cert-one-chosen-settings&speed=0');
  await click(`#ios [data-act="tab"][data-id="cast"]`, '选了一半去首页');
  const certLeft = await certLook();
  check(certLeft.issue?.title === '尚未导入 MFi 证书' && certLeft.progress === null && (await page.eval(`live.certDraft`)) === null, 'MFi 证书：离开选的那一页，先前选的那一样丢掉', JSON.stringify([certLeft.issue, certLeft.progress]));
  // 首页那一组上的按钮也是去选文件：选了一样，同一句说在首页那一组里
  await pickFiles(['key'], '在首页先选私钥');
  const certHomeOne = await certLook();
  check(certHomeOne.progress === '已选择：私钥；尚缺：证书链' && certHomeOne.cars === 0, 'MFi 证书：从首页选的，那一句说在首页那一组里', JSON.stringify(certHomeOne.progress));
  await pickFiles(['chain'], '在首页再选证书链');
  const certHomeDone = await certLook();
  check(certHomeDone.issue === null && certHomeDone.cars > 0, 'MFi 证书：从首页导入成了，那一组撤掉、车机列出来', JSON.stringify([certHomeDone.issue, certHomeDone.cars]));
  // 上次用的车机就在旁边：没有证书不自动连；导入成了当场连它，不用等它下线再出现
  await load('preset=cert-missing-remembered&speed=0');
  check((await page.eval(`live.snap.session === null && live.snap.receivers.rows.some((r) => r.isLastUsed)`)) === true, 'MFi 证书：没有证书时，上次用的车机在列表里也不自动连');
  await pickFiles(['tar'], '一个 tar');
  check((await page.eval(`live.snap.session?.peer.identity`)) === 'HU-0001', 'MFi 证书：导入成了，上次用的车机就在列表里，当场连它', String(await page.eval(`JSON.stringify(live.snap.session?.peer ?? null)`)));
  // 这台车机的「自动连接」关着：导入成了也不自己连它（证书这一路和它重新出现那一路看的是同一个开关）
  await load('preset=cert-missing-remembered&speed=0');
  await page.eval(`(() => { live.setCarAutoConnect(false, 'easyconn.reverse|HU-0001'); return 1; })()`);
  await pickFiles(['tar'], '一个 tar（这台车机的自动连接关着）');
  const certAutoOff = await page.eval(`[live.snap.session?.peer?.identity ?? null, live.snap.accessoryIdentity?.kind ?? null, live.snap.receivers.rows.some((r) => r.isLastUsed)]`);
  check(eq(certAutoOff, [null, 'imported', true]), 'MFi 证书：这台车机的「自动连接」关着时，导入成了也不自己连它', JSON.stringify(certAutoOff));
  // ⑤ 过期的能导入、照样算已导入：状态那一行明说「已过期」（提醒的颜色），下面是日期；还没生效、日期读不懂各一种
  await load('preset=cert-expired&speed=0');
  const certExpired = await certLook();
  check(certExpired.state === '已过期' && certExpired.warns && certExpired.detail === '有效期至 2026年1月1日' && JSON.stringify(certExpired.buttons) === JSON.stringify(['更换 MFi 证书', '移除 MFi 证书']) && certExpired.about === '已过期',
    'MFi 证书：过期的照样能用，状态那一行明说「已过期」和日期', JSON.stringify(certExpired));
  await click(`#ios [data-act="tab"][data-id="cast"]`, '回首页（证书已过期）');
  const certExpiredHome = await certLook();
  check(certExpiredHome.issue === null && certExpiredHome.cars > 0, 'MFi 证书：过期不拦，首页照常');
  await load('preset=cert-not-yet-valid&speed=0');
  const certEarly = await certLook();
  check(certEarly.state === '尚未生效' && certEarly.warns && certEarly.detail === '2027年1月1日起生效', 'MFi 证书：还没生效的写「尚未生效」和哪天起', JSON.stringify(certEarly));
  await load('preset=cert-undated&speed=0');
  const certUndated = await certLook();
  check(certUndated.state === '已导入' && !certUndated.warns && certUndated.detail === null, 'MFi 证书：证书上的日期读不懂时只写「已导入」，不另写一句', JSON.stringify(certUndated));
  // 「暂时读不到」和「没有」是两句不同的话：不提导入、不给导入的按钮；首页车机照列
  await load('preset=cert-unreadable&speed=0');
  const certLocked = await certLook();
  check(JSON.stringify(certLocked.issue) === JSON.stringify({ title: '暂时无法读取 MFi 证书', message: '请解锁手机后重试。', button: '重试', footer: null }) && certLocked.cars > 0 && !certLocked.page.includes(importWord),
    'MFi 证书：这一刻读不出时首页说「暂时无法读取」、给「重试」，不提导入，车机照列', JSON.stringify(certLocked.issue) + ' cars=' + certLocked.cars);
  await load('preset=cert-unreadable-settings&speed=0');
  const certLockedSettings = await certLook();
  check(certLockedSettings.state === '暂时无法读取' && certLockedSettings.warns && JSON.stringify(certLockedSettings.buttons) === JSON.stringify(['重试']) && certLockedSettings.footer === '请解锁手机后重试。'
    && !certLockedSettings.page.includes(importWord), 'MFi 证书：读不出时设置里只给「重试」，不给导入的按钮', JSON.stringify(certLockedSettings));
  await click(`#ios .cert-group [data-act="cert-reread"]`, '「重试」');
  check((await certLook()).state === '已导入', 'MFi 证书：读得出来了，状态回到「已导入」');
  // 移除前先问一句；移除之后回到「未导入」
  await load('preset=cert-imported&speed=0');
  await click(`#ios .cert-group [data-act="cert-remove"]`, '「移除 MFi 证书」');
  const removeAsk = await page.eval(`document.querySelector('#ios .asheet')?.innerText ?? ''`);
  check(removeAsk.includes('移除后无法投屏，需重新导入。') && removeAsk.includes('移除 MFi 证书') && removeAsk.includes('取消'), 'MFi 证书：移除前先问一句', removeAsk);
  await click(`#ios .asheet [data-act="dialog-cancel"]`, '「取消」');
  check((await certLook()).state === '已导入', 'MFi 证书：取消了就不移除');
  await click(`#ios .cert-group [data-act="cert-remove"]`, '再点「移除 MFi 证书」');
  await click(`#ios .asheet [data-act="dialog-cert-remove"]`, '确认移除');
  check((await certLook()).state === '未导入', 'MFi 证书：移除之后回到「未导入」');
  // 投着的时候：设置里页脚多一句几时生效；证书这时被移除，首页照常显示正在投的那一台
  await load('preset=cert-casting&speed=0');
  check((await certLook()).footer === '证书仅保存在本机。更换手机或重新安装后，可能需重新导入。更换或移除后，下次投屏时生效。', 'MFi 证书：投着的时候页脚说更换、移除几时生效', (await certLook()).footer);
  await load('preset=cert-removed-while-casting&speed=0');
  const certGoneCasting = await certLook();
  check(certGoneCasting.issue === null && certGoneCasting.cars > 0 && (await page.eval(`!!live.snap.session`)) === true, 'MFi 证书：正投着时证书没了，首页不拿「尚未导入」盖住正在投的那一台', JSON.stringify(certGoneCasting.issue));
  // ③ 每一种没成各一句：种类和 Swift 的 AccessoryIdentityImportProblem 一一对上，每一句都说得出、互不相同、说了能怎么办
  const portsSource = readFileSync(join(root, 'Sources/CastLinkPorts/AccessoryIdentityImporting.swift'), 'utf8');
  const problemEnum = portsSource.slice(portsSource.indexOf('public enum AccessoryIdentityImportProblem'), portsSource.indexOf('/// 收进用户选的一批文件之后的情形。'));
  const swiftProblems = [...problemEnum.matchAll(/^\s*case (\w+)$/gm)].map((m) => m[1]);
  const protoProblems = JSON.parse(await page.eval(`JSON.stringify(copyOf('zh').b.cert.problems)`));
  check(swiftProblems.length >= 15 && JSON.stringify(Object.keys(protoProblems)) === JSON.stringify(swiftProblems) && JSON.stringify(await page.eval(`Object.keys(copyOf('en').b.cert.problems)`)) === JSON.stringify(swiftProblems),
    'MFi 证书：没成的种类和 Swift 的那张表一一对上（中英都有）', `Swift ${swiftProblems.join(',')}｜原型 ${Object.keys(protoProblems).join(',')}`);
  const problemSaid = [];
  for (const name of swiftProblems) {
    await load(`preset=cert-problem-${name}&speed=0`);
    const look = await certLook();
    if (look.problem !== protoProblems[name] || !/，请.+。$/.test(look.problem ?? '')) problemSaid.push(`${name}：${look.problem}`);
  }
  check(problemSaid.length === 0 && new Set(Object.values(protoProblems)).size === swiftProblems.length, 'MFi 证书：每一种没成都有自己的一句，说清哪里不对、能怎么办', problemSaid.join('；'));
  // 因为证书没投成的那一次（= CastPresentation.certificateFix）：「重试」是白试——首页那一行和详情的按钮换成去换
  // 证书，建议说证书此刻的情形；从这里点进去换，两样齐了存好就接着投那一台
  await load('preset=fail-cert-expired&speed=0');
  const certFail = await bText();
  check(certFail.includes('手机未接受配件身份') && certFail.includes('MFi 证书已过期，请更换。') && !certFail.includes('请确认 MFi 证书可用') && eq(await detailButtons(), ['更换 MFi 证书']),
    '因为证书没投成、导入的那一套已过期：详情说证书已过期，按钮只有「更换 MFi 证书」，没有「重试」', certFail.slice(0, 200));
  await click(`#ios [data-act="back"]`, '回首页');
  const certFailHome = await page.eval(`[...document.querySelectorAll('#ios .home-action')].map((b) => b.innerText.trim() + '|' + b.dataset.act)`);
  check(eq(certFailHome, ['更换 MFi 证书|cert-choose']), '首页那一行的「重试」也换成「更换 MFi 证书」', JSON.stringify(certFailHome));
  const replaceFromFailure = async (button, what) => {
    await click(button, what);
    for (const id of ['chain', 'key']) await click(`#ios .sheet [data-act="cert-pick"][data-id="${id}"]`, `勾「${id}」`);
    await click(`#ios .sheet [data-act="cert-open"]`, '「打开」');
    return page.eval(`JSON.stringify({ casting: live.snap.session?.peer.identity ?? null, failure: live.snap.lastFailure?.reason ?? null, identity: live.snap.accessoryIdentity?.kind ?? null, pending: live.ui.certThenCast ?? null, sheet: live.ui.sheet?.kind ?? null })`);
  };
  const stored = { casting: 'HU-0001', failure: null, identity: 'imported', pending: null, sheet: null };
  const fromHome = await replaceFromFailure(`#ios .home-action[data-act="cert-choose"]`, '首页那一行的「更换 MFi 证书」');
  check(fromHome === JSON.stringify(stored), '从首页失败的那一行换证书：两样齐了存好，接着投那一台，那一次失败不再提', fromHome);
  await load('preset=fail-cert-reimport&speed=0');
  const certGone = await bText();
  check(certGone.includes('缺少可用的 MFi 证书') && certGone.includes('请重新导入 MFi 证书。') && eq(await detailButtons(), ['更换 MFi 证书']),
    '因为证书没投成、说缺少证书而导入过一套：详情说重新导入，按钮「更换 MFi 证书」', certGone.slice(0, 200));
  const fromDetail = await replaceFromFailure(`#ios .detail-head ~ [data-act="cert-choose"]`, '详情里的「更换 MFi 证书」');
  check(fromDetail === JSON.stringify(stored), '从详情换证书：存好一样接着投那一台', fromDetail);
  // 选了一半点取消：不导了，也不再记着「存好接着投」——之后从设置里导入不替用户投
  await load('preset=fail-cert-expired&speed=0');
  await click(`#ios .detail-head ~ [data-act="cert-choose"]`, '详情里的「更换 MFi 证书」');
  const pendingCast = await page.eval(`live.ui.certThenCast ?? null`);
  await click(`#ios [data-act="sheet-cancel"]`, '文件选择里的「取消」');
  check(typeof pendingCast === 'string' && pendingCast.length > 0 && (await page.eval(`live.ui.certThenCast == null && !live.snap.session && live.snap.lastFailure?.reason === 'identityRejected'`)) === true,
    '在文件选择里点取消：不再记着存好接着投，失败那一句照旧', String(pendingCast));
  // 给不出这个按钮的照平常的：证书没过期而手机没接受（不知道是不是证书的事）——「重试」
  await page.eval(`(() => { live.world.identity = 'imported'; live.accessoryIdentityChanged(); live.emit(); })()`);
  await sleep(150);
  check(eq(await detailButtons(), ['重试']) && (await bText()).includes('请确认 MFi 证书可用'), '手机没接受而证书没过期：照平常的建议和「重试」，不叫用户换证书', JSON.stringify(await detailButtons()));
  // 安装包里带着证书、手机没接受配件身份（= CastPresentation.failure(_:receiver:identity:)）：这种包里证书看不到、也换不了，
  // 建议不叫人「确认 MFi 证书可用」，说手机上解决不了、请导出诊断；整页不提证书，按钮照旧「重试」
  await load('preset=fail-cert-built-in&speed=0');
  const certBuiltIn = await bText();
  check((await page.eval(`live.snap.accessoryIdentity?.kind + '|' + live.snap.lastFailure?.reason`)) === 'bundled|identityRejected' && certBuiltIn.includes('手机未接受配件身份')
    && certBuiltIn.includes('此问题无法在手机上自行解决。请在「设置 › 诊断信息」中导出诊断信息，便于查找原因。') && !certBuiltIn.includes('请确认') && !certBuiltIn.includes(certName.trim())
    && eq(await detailButtons(), ['重试']),
    '带着证书的包里手机没接受配件身份：详情说手机上解决不了、请导出诊断，不叫人确认证书、整页不提证书，按钮「重试」', certBuiltIn.slice(0, 240));
  await click(`#ios [data-act="back"]`, '回首页（带着证书的包、没投成）');
  const certBuiltInHome = await page.eval(`JSON.stringify({ buttons: [...document.querySelectorAll('#ios .home-action')].map((b) => b.innerText.trim()), text: document.querySelector('#ios-main').innerText })`);
  check(eq(JSON.parse(certBuiltInHome).buttons, ['重试']) && !JSON.parse(certBuiltInHome).text.includes(certName.trim()), '首页那一行照旧「重试」，也不提证书', certBuiltInHome.slice(0, 200));
  // 折行时末行不少于三个字、不横向溢出、能点的至少 44×44：每一种状态、每一种没成，竖放横放都量
  const certPresets = ['cert-missing', 'cert-missing-settings', 'cert-picker', 'cert-one-chosen', 'cert-one-chosen-settings', 'cert-imported', 'cert-expired', 'cert-not-yet-valid', 'cert-undated',
    'cert-replacing', 'cert-reading', 'cert-reading-home', 'cert-unreadable', 'cert-unreadable-settings', 'cert-bundled', 'cert-broken-bundle', 'cert-broken-bundle-settings', 'cert-remove', 'cert-casting',
    ...swiftProblems.map((name) => `cert-problem-${name}`)];
  const certWidows = [], certSmall = [], certOverflow = [], certContext = [];
  for (const orient of ['portrait', 'landscape']) for (const preset of certPresets) {
    await load(`preset=${preset}&orient=${orient}&speed=0`);
    const r = await page.eval(`(() => {
      const s = parseFloat(getComputedStyle(document.querySelector('#live-wrap')).getPropertyValue('--s')) || 1;
      const widows = [];
      for (const el of document.querySelectorAll('#ios .cert-group .t, #ios .cert-group .s, #ios .cert-group .trail, #ios .cert-group .gf, #ios .cert-note, #ios .cert-issue .t, #ios .cert-issue .s, #ios .cert-issue .gf, #ios .as-msg, #ios .sheet .gf, #ios .sheet .row .t')) {
        if (el.offsetParent === null || !/[\u4e00-\u9fff]/.test(el.innerText)) continue;
        const tops = [], range = document.createRange(), walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        for (let n = walker.nextNode(); n; n = walker.nextNode()) for (let i = 0; i < n.length; i++) {
          if (/\s/.test(n.data[i])) continue;
          range.setStart(n, i); range.setEnd(n, i + 1);
          const rect = range.getBoundingClientRect();
          if (rect.width || rect.height) tops.push(rect.top + rect.height / 2);
        }
        if (tops.length < 2) continue;
        const lineHeight = parseFloat(getComputedStyle(el).fontSize) * s;
        const last = Math.max(...tops), first = Math.min(...tops);
        if (last - first < lineHeight / 2) continue;
        if (tops.filter((t) => last - t < lineHeight / 2).length < 3) widows.push(el.innerText.trim().slice(-10));
      }
      const small = [...document.querySelectorAll('#ios .cert-group button, #ios .cert-issue button, #ios .layer button')]
        .filter((b) => b.offsetParent !== null)
        .map((b) => { const r = b.getBoundingClientRect(); return b.dataset.act + ' ' + Math.round(r.width / s) + '×' + Math.round(r.height / s); })
        .filter((x) => { const [w, h] = x.split(' ')[1].split('×').map(Number); return w < 44 || h < 44; });
      const c = document.querySelector('#ios-main .content');
      const state = document.querySelector('#ios [data-cert="state"]');
      // 设置里那一组：竖放时上一组的小标题也在屏上——各个场景滚到同一个位置（那一组高矮不一样，不能各滚各的）
      const group = document.querySelector('#ios .cert-group'), header = group?.previousElementSibling?.querySelector('.gh');
      const view = c.getBoundingClientRect(), rect = header?.getBoundingClientRect();
      const context = !group || !header ? null : rect.top >= view.top - 1 && rect.bottom <= view.bottom + 1;
      return { widows, small, overflow: c.scrollWidth > c.clientWidth + 1, stateCut: !!state && state.scrollWidth > state.clientWidth + 1, context };
    })()`);
    for (const w of r.widows) certWidows.push(`${preset}/${orient}：…${w}`);
    for (const x of r.small) certSmall.push(`${preset}/${orient}: ${x}`);
    if (r.overflow || r.stateCut) certOverflow.push(`${preset}/${orient}`);
    if (orient === 'portrait' && r.context === false) certContext.push(preset);
  }
  check(certContext.length === 0, 'MFi 证书：设置里那一组的各个场景竖放时滚到同一个位置，上一组的小标题都在屏上', certContext.join('、'));
  check(certWidows.length === 0, 'MFi 证书：每一种状态、每一种没成，折行时末行不少于三个字（竖放横放）', certWidows.join('；'));
  check(certSmall.length === 0 && certOverflow.length === 0, 'MFi 证书：能点的都至少 44×44，不横向溢出，状态那个词不被截断', [...certSmall, ...certOverflow].join('；'));
  // 特大字号（原型里最大的一档）：证书上的日期那一行占整行宽、不折成两行；名字放不下就折行，不截断；状态那个词不被挤出去。
  // 头一版日期在名字底下、和右边的值挤同一行，这一档下「有效期至 2027年5月1日」的「日」掉到了下一行
  const certLarge = [];
  for (const [preset, lang] of [['cert-imported', 'zh'], ['cert-expired', 'zh'], ['cert-not-yet-valid', 'zh'], ['cert-expired', 'en'], ['cert-missing-settings', 'en'], ['cert-broken-bundle-settings', 'en']]) {
    await load(`preset=${preset}&lang=${lang}&dt=1.35&speed=0`);
    const r = await page.eval(`(() => {
      const out = [];
      const detail = document.querySelector('#ios .cert-group .row .s');
      if (detail && detail.offsetHeight > parseFloat(getComputedStyle(detail).lineHeight) * 1.5) out.push('日期折行');
      for (const el of document.querySelectorAll('#ios .cert-group .cert-head .t, #ios .cert-about .t')) if (el.scrollWidth > el.clientWidth + 1) out.push('名字被截断');
      const c = document.querySelector('#ios-main .content').getBoundingClientRect();
      for (const el of document.querySelectorAll('#ios [data-cert="state"], #ios [data-cert="about"]')) if (el.getBoundingClientRect().right > c.right + 1 || el.scrollWidth > el.clientWidth + 1) out.push('状态被挤出去');
      if (!document.querySelector('#ios [data-cert="state"], #ios [data-cert="about"]')) out.push('没画出来');
      return out;
    })()`);
    for (const x of r) certLarge.push(`${preset}（${lang}）：${x}`);
  }
  check(certLarge.length === 0, 'MFi 证书：特大字号下日期那一行不折、名字不截断、状态那个词不被挤出去', certLarge.join('；'));
  // 英文那一套：同样的三处
  await load('preset=cert-expired&lang=en&speed=0');
  const certEnglish = await certLook();
  check(certEnglish.state === 'Expired' && certEnglish.detail === 'Valid until Jan 1, 2026' && JSON.stringify(certEnglish.buttons) === JSON.stringify(['Replace MFi Certificate', 'Remove MFi Certificate']) && certEnglish.about === 'Expired',
    'MFi 证书（英文）：状态、日期、两个按钮', JSON.stringify(certEnglish));
  await load('preset=cert-one-chosen&lang=en&speed=0');
  const certEnglishHome = await certLook();
  check(JSON.stringify(certEnglishHome.issue) === JSON.stringify({ title: 'No MFi Certificate Imported', message: 'Casting needs an MFi certificate.', button: 'Import MFi Certificate', footer: 'Choose the MFi certificate’s chain and private key, or a zip or tar archive that contains both.' })
    && certEnglishHome.progress === 'Selected: certificate chain. Still needed: private key.', 'MFi 证书（英文）：首页那一组和「还差哪样」', JSON.stringify([certEnglishHome.issue, certEnglishHome.progress]));
  // 英文的页脚是几句拼的：句子之间空一格（头一版投着时那两句是直接接上的）
  await load('preset=cert-casting&lang=en&speed=0');
  const certEnglishCasting = (await certLook()).footer;
  check(certEnglishCasting === 'The certificate stays on this phone. After changing phones or reinstalling, it may have to be imported again. Replacing or removing it takes effect at the next cast.',
    'MFi 证书（英文）：页脚几句之间空一格', certEnglishCasting);
  // ② 叫法和动词只写一处：文案表里别处不直接写（整行的注释不算）；Swift 那边由 CastCopyTests 卡着
  const v2Code = v2Block.replace(/^\s*\/\/.*$/gm, '');
  const directCertTerms = v2Code.match(/MFi 证书|导入|MFi certificate/gi) ?? [];
  // 中文句子里用的那一项前面带一个空格（它前面都是汉字：「导入 MFi 证书」），句首和标题用不带空格的那一项（= CastCopy.Terms）
  check(directCertTerms.length === 0
    && (await page.eval(`[TERMS.zh.certificateTitle, TERMS.zh.certificate, TERMS.zh.importing, TERMS.en.certificate, TERMS.en.certificateTitle].join('|')`)) === 'MFi 证书| MFi 证书|导入|MFi certificate|MFi Certificate',
    'MFi 证书的叫法和「导入」只写在 TERMS 里，文案表里不直接写', directCertTerms.join('、'));
  // 一台车机都还没找到：先只转圈；搜了 8 秒还是空的，下面只一句怎么连，不列清单、不提个人热点（那条路不通）
  await load('preset=first&speed=0');
  check(!(await bText()).includes('连接车机热点') && (await bText()).includes('正在搜索车机'), '刚开始搜：先只一句「正在搜索车机」', (await bText()).slice(0, 120));
  await load('preset=searching-long&speed=0');
  const searchingLong = await bText();
  // 那一句分手机连没连着 Wi‑Fi 两种说（见「手机在不在车机的网络上」那一段）；默认的这一种只开着个人热点 = 没连 Wi‑Fi
  check(searchingLong.includes('正在搜索车机') && searchingLong.includes('手机未连接 Wi‑Fi。请在手机的「设置 › 无线局域网」中连接车机热点，并在车机上打开投屏应用。') && !searchingLong.includes('个人热点') && !searchingLong.split('\n').map((l) => l.trim()).includes('在车机上打开投屏应用'),
    '搜了 8 秒还是空的：下面只一句怎么连（不列清单、不提个人热点）', searchingLong.slice(0, 200));
  // 蓝牙这条路用得上时（手机的蓝牙能用、选的是蓝牙帮得上的那种协议）那一句不叫人先去连热点：App 自己在蓝牙里找车机。
  // 听满一段还没听到，换成「未通过蓝牙发现车机…」那一句（两句是一套：都说在车机上打开投屏应用，后一句才补手动连）。
  // 蓝牙关着、没允许、还没问过，或者选的协议用不着蓝牙：照手动那一句
  const hintLine = () => page.eval(`document.querySelector('#ios .search-group .gf')?.innerText.trim() ?? ''`);
  await load('preset=searching-bluetooth&speed=0');
  const hintBluetooth = await hintLine();
  await page.eval(`(() => { live.advance(8000); live.emit(); return 1; })()`);
  await sleep(250);
  const hintNotHeard = await hintLine();
  check(hintBluetooth === '请在车机上打开投屏应用，并让手机靠近车机。' && !/热点|无线局域网|设置/.test(hintBluetooth)
    && hintNotHeard === '未通过蓝牙发现车机。请在车机上打开投屏应用，并停留在其界面。也可在手机的「设置 › 无线局域网」中连接车机热点。',
    '搜了 8 秒还空着、蓝牙能用：只说「请在车机上打开投屏应用，并让手机靠近车机。」，不提热点；听满一段没听到换成「未通过蓝牙发现车机…」', JSON.stringify([hintBluetooth, hintNotHeard]));
  const hintWhen = {};
  for (const state of ['off', 'denied', 'unknown']) {
    await load('preset=searching-bluetooth&speed=0');
    await page.eval(`(() => { live.world.bt = '${state}'; live.emit(); return 1; })()`);
    await sleep(250);
    hintWhen[state] = await hintLine();
  }
  await load('preset=searching-bluetooth&speed=0');
  await page.eval(`(() => { live.act('protocol', { id: 'carlife' }, copyOf('zh')); live.ui.tab = 'cast'; live.advance(9000); live.emit(); return 1; })()`);
  await sleep(250);
  hintWhen.carlife = await hintLine();
  const manualHint = '手机未连接 Wi‑Fi。请在手机的「设置 › 无线局域网」中连接车机热点，并在车机上打开投屏应用。';
  check(['off', 'denied', 'unknown', 'carlife'].every((k) => hintWhen[k] === manualHint),
    '蓝牙关着、没允许、还没问过，或者选的协议用不着蓝牙：那一句照手动的说', JSON.stringify(hintWhen));
  await load('preset=searching-bluetooth&speed=0&lang=en');
  check((await hintLine()) === 'Open the projection app on the car and keep the phone near the car.', '蓝牙能用时那一句的英文', await hintLine());
  // 最前面有蓝牙那一组在说话时（听到了车机；那一回没成）：「正在搜索车机」那一行照样在，下面搜满 8 秒也不另说怎么连——
  // 上面明明写着「蓝牙已发现」、给着「开始投屏」，下面再叫人「打开投屏应用、靠近车机」读着像还没找到
  const hintUnder = {};
  for (const preset of ['ble-nearby', 'ble-car-failed']) {
    await load(`preset=${preset}&speed=0`);
    await page.eval(`(() => { live.advance(12000); live.emit(); return 1; })()`);
    await sleep(250);
    hintUnder[preset] = await page.eval(`({ group: !!document.querySelector('#ios .content .home-row'), searching: document.querySelector('#ios .search-group .row .t')?.innerText.trim() ?? null, hint: document.querySelector('#ios .search-group .gf')?.innerText.trim() ?? null })`);
  }
  check(['ble-nearby', 'ble-car-failed'].every((p) => eq(hintUnder[p], { group: true, searching: '正在搜索车机', hint: null })),
    '蓝牙那一组在说话时（听到了 / 没成）：下面「正在搜索车机」那一行在，搜满 8 秒也不另说怎么连', JSON.stringify(hintUnder));
  // 认不出是哪台车的那一次没成（一台都没记过、头一趟经蓝牙开的投屏没连上）：点进那一次的详情，「车载界面」那一组不给
  // 「车机热点」一行——填了这台车用不上；屏幕 DPI 那一行照旧。记着上次用的那一台时，那一组说的是那一台，照常给
  const interfaceRows = () => page.eval(`[...document.querySelectorAll('#ios .content section.group')].filter((g) => g.querySelector('.gh')?.innerText.trim() === '车载界面').flatMap((g) => [...g.querySelectorAll('.row .t')].map((t) => t.innerText.trim()))`);
  await load('preset=ble-cast-not-joined&speed=0');
  await click('#ios .content .home-row', '没连成的那一组的名字那一行');
  const namelessRows = await interfaceRows();
  await load('preset=ble-cast-not-joined&speed=0');
  await page.eval(`(() => { live.store.lastReceiver = { ...CAR_MEMORY }; live.snap.lastReceiver = { ...CAR_MEMORY }; live.emit(); return 1; })()`);
  await sleep(200);
  const ownedRows = await page.eval(`(() => { const d = document.createElement('div'); d.innerHTML = interfaceGroupB(live, copyOf('zh'), live.snap.failedPeer); return [...d.querySelectorAll('.row .t')].map((t) => t.innerText.trim()); })()`);
  check(eq(namelessRows, ['屏幕 DPI']) && ownedRows.includes('屏幕 DPI') && ownedRows.length === namelessRows.length + 1,
    '认不出是哪台车的那一次没成：详情「车载界面」那一组只有「屏幕 DPI」，没有热点那一行；记着上次用的那一台时照常给', JSON.stringify([namelessRows, ownedRows]));
  // 蓝牙什么时候问授权：引导走完、允许了本地网络之后紧接着问（App 头一次听蓝牙的那一下）；没授权时照没有蓝牙的样子。
  // 听到车机之后那一组怎么摆、点了怎么走，在上面「蓝牙听到的车机」那一段（原来这里验的是更早的一版草样：只说一句「在附近」、
  // 列表里多一行、取不到就弹 Wi‑Fi 表单——都和主干上做出来的不一样，已换掉）
  await load('preset=ble-permission&speed=0');
  const btPromptText = await page.eval(`document.querySelector('#ios .alert')?.innerText ?? ''`);
  check(btPromptText.includes('“CastLink”想要使用蓝牙') && btPromptText.includes('CastLink 需要使用蓝牙，以发现车机并获取连接所需的信息。'), '蓝牙授权：引导走完、答了本地网络的许可之后紧接着问', btPromptText);
  await load('preset=ble-nearby&speed=0');
  check((await bText()).includes('蓝牙已发现'), '前提：授权了、听到了，那一组在', (await bText()).slice(0, 120));
  await page.eval(`live.world.bt = 'denied'; live.emit();`);
  await sleep(200);
  check(!(await bText()).includes('蓝牙已发现') && (await bText()).includes('正在搜索车机') && eq(await homeActions(), []), '蓝牙没授权：那一组不出现，照没有蓝牙的样子', (await bText()).slice(0, 120));
  // 蓝牙听了一阵没听到车机、网络上也没找到（= CastPresentation.bluetoothNotHeardAdvice）：「正在搜索车机」
  // 下面换成那一句。蓝牙一直听、没有时间上限，这一句不会到点换话，也不叫人重新打开 App；
  // 听到了、选了别的协议、没许蓝牙、清单里有车机都不说
  const notHeardZh = '未通过蓝牙发现车机。请在车机上打开投屏应用，并停留在其界面。也可在手机的「设置 › 无线局域网」中连接车机热点。';
  await load('preset=ble-not-heard&speed=0');
  let notHeardText = await bText();
  check(notHeardText.includes('正在搜索车机') && notHeardText.includes(notHeardZh) && !notHeardText.includes('请将手机连接到车机热点，并在车机上打开投屏应用') && !notHeardText.includes('蓝牙已发现'),
    '蓝牙听了一段没听到车机：「正在搜索车机」下面说没发现、在车机上做什么、也可手动连（不再另说平常那一句，没有蓝牙那一组）', notHeardText.slice(0, 200));
  check(!notHeardText.includes('重新打开 CastLink') && !/亿连|广播|180|分钟/.test(notHeardText.split('正在搜索车机')[1] ?? ''), '这一轮还在听：不叫人回 App；不写第三方的名字、广播、多久', notHeardText.slice(0, 200));
  check((await page.eval(`!/然后重新打开 CastLink|then reopen CastLink/.test(document.documentElement.innerHTML)`)) === true, '整份原型里没有「然后重新打开 CastLink」那半句（App 里没有这一句）');
  const notHeardWhen = await page.eval(`(() => {
    const P = (preset) => { const p = new Proto({}); p.applyPreset(preset); return p; };
    const zh = copyOf('zh');
    const said = (p) => bleNotHeardB(p, zh);
    const out = {};
    let p = P('ble-not-heard'); out.listening = said(p);
    p.advance(30 * 60000); out.halfAnHourOn = said(p);
    p = new Proto({}); p.world.bt = 'allowed'; p.boot(); p.startDiscovery(); p.advance(14000); out.early = said(p);
    p = P('ble-not-heard'); p.world.bleCar = 'headunit'; out.heard = said(p);
    p = P('ble-not-heard'); p.world.bt = 'denied'; out.denied = said(p);
    p = P('ble-not-heard'); p.act('protocol', { id: 'carlife' }, zh); p.advance(20000); out.otherProtocol = said(p);
    return out;
  })()`);
  check(notHeardWhen.listening === notHeardZh && notHeardWhen.halfAnHourOn === notHeardZh && notHeardWhen.early === null && notHeardWhen.heard === null && notHeardWhen.denied === null && notHeardWhen.otherProtocol === null,
    '那一句只在许了蓝牙、蓝牙里没有车机、选的是亿连、听满了一段（15 秒）时说；一直听着，半小时过去还是这一句、不叫人回 App', JSON.stringify(notHeardWhen));
  await load('preset=list&speed=0');
  check(!(await bText()).includes('未通过蓝牙发现车机'), '清单里有车机：不说蓝牙那一句', (await bText()).slice(0, 120));
  // 走完之后：投的是这一台；出了画面，车机在蓝牙里给的 Wi‑Fi 记在这台名下，下次不用再问车机
  await load('preset=ble-nearby&speed=0');
  await click(`#ios .content .home-action[data-act="ble-start"]`, '蓝牙那一组的「开始投屏」');
  await page.eval(`(() => { for (let i = 0; i < 60 && live.snap.session?.phase.kind !== 'streaming'; i += 1) live.advance(500); live.emit(); })()`);
  await sleep(200);
  check((await page.eval(`live.snap.session?.phase.kind === 'streaming' && live.snap.session?.peer.identity === 'HU-0001' && live.store.wifis?.['easyconn.reverse|HU-0001']?.name === 'Car-AP'`)) === true,
    '蓝牙走完就开投这一台、出了画面；拿到的 Wi‑Fi 记在这台名下');
  // 车机的投屏软件没激活：单列一种原因，建议照车机上那句提示说
  await load('preset=fail-notactivated');
  const notActivated = await bText();
  check(notActivated.includes('车机的投屏应用尚未激活') && notActivated.includes('此授权属于车机上的投屏应用，CastLink 无法代为激活') && notActivated.includes('请用已联网的安卓手机') && notActivated.includes('向此车机投屏一次即可激活')
    && !notActivated.includes('确认后重试') && !notActivated.includes('就能投') && !notActivated.includes('即可投屏') && !notActivated.includes('不在列表中'),
    '车机软件没激活，详情说是谁的授权、用安卓手机连一次激活，不叫人确认后重试、不说激活了就能投', notActivated.slice(0, 200));
  await load('preset=fail-notactivated-gone');
  const notActivatedGone = await bText();
  check(notActivatedGone.includes('此授权属于车机上的投屏应用') && notActivatedGone.includes('车机已不在列表中。在车机上重新打开投屏应用后，车机将重新出现，可能需要一分钟。'),
    '未激活之后车机离开了列表：重试不了，详情说怎么让它回来，不留死胡同', notActivatedGone.slice(0, 260));
  // 车载界面在「传输画面」这一步最长停 45 秒：转圈的那一步写在等车载界面、可能要等几十秒。
  // 页面上的时间是真走的，原型里这一步只停半秒多，所以用一份不走时间的来读
  await loadPreset('list');
  const waitingInCar = JSON.parse(await page.eval(`(() => {
    const p = new Proto(); p.applyPreset('starting');
    const v = sessionView(p, copyOf('zh'), 'zh'), ss = p.snap.session;
    return JSON.stringify({ kind: ss && ss.phase.kind, source: ss && ss.source, title: v.title, detail: v.detail });
  })()`));
  check(waitingInCar.kind === 'starting' && waitingInCar.source === 'carplay.same-device' && waitingInCar.title === '已连接，正在等待车载界面' && waitingInCar.detail === '手机的车载界面就绪后将显示画面，可能需要数十秒。',
    '车载界面在「已连接」这一步，那一行说在等它，详情说可能要等几十秒', JSON.stringify(waitingInCar));
  // 投屏记录：只从车机详情进（设置 › 诊断信息里没有这个入口了）；一次投屏一行，失败的写结果；详情列出车载界面走到哪一步、
  // 停在哪，能复制原始记录。设置页也没有「连接」那一组了：自动连接跟着车机走，在车机详情里
  await loadPreset('settings');
  const settingsHeads = await page.eval(`[...document.querySelectorAll('#ios .content .gh')].map((h) => h.innerText.trim())`);
  check((await page.eval(`document.querySelectorAll('#ios .content [data-id="recent-casts"], #ios .content [data-act="toggle-auto"], #ios .content [data-act="forget"]').length`)) === 0
    && !/投屏记录|自动连接|上次连接的车机|忽略此车机/.test(await bText()) && eq(settingsHeads, ['画面', '声音', '诊断信息', '关于']),
    '设置页没有「连接」那一组（自动连接上次的车机、上次连接的车机、忽略此车机），诊断信息里也没有「投屏记录」入口', JSON.stringify(settingsHeads));
  await loadPreset('recent-casts');
  const recentWhere = await page.eval(`({ tab: live.ui.tab, stack: live.ui.castStack.join('/'), back: document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null, title: document.querySelector('#ios .nav-title')?.innerText.trim() ?? null })`);
  check(eq(recentWhere, { tab: 'cast', stack: 'session/recent-casts', back: '我的车', title: '投屏记录' }), '「投屏记录」在车机详情底下、同一个标签里：返回写的是那台车机的名字', JSON.stringify(recentWhere));
  const histText = await bText();
  check(histText.includes('投屏记录') && histText.includes('21:04 · 投屏内容未能开始') && histText.includes('在 CastLink 中停止') && histText.includes('19:52 · 未正常结束（当时在前台）'),
    '投屏记录：一次投屏一行，写时刻和结果；投着的时候 App 没了，说得出当时在前台', histText.slice(0, 260));
  await click(`#ios [data-act="cast-open"][data-id="0"]`, '点开卡在控制连接的那一次');
  const histDetail = await bText();
  // 精简的进度：四段，准备连接带着发没发 Wi‑Fi；过不去的那一段写人话、代号在后面；十几步的细分不在页面上
  check(['中止于：控制连接 · 手机未发起连接', '连接过程', '准备连接', '+1.7 秒 · 未发送热点', '手机连接', '手机未发起连接', 'control_connect_timeout', '配对验证', '传输画面', '未到达', '查看日志', '复制本次原始记录'].every((t) => histDetail.includes(t))
    && !histDetail.includes('MFi 证书') && !histDetail.includes('系统配件服务'),
    '详情：连接过程并成四段（准备连接 / 手机连接 / 配对验证 / 传输画面），过不去的写人话和代号，细分步骤不再一条条列', histDetail.slice(0, 300));
  check(!/carplay|iap2|easyconn/i.test(histDetail), '这一页上不出现原始主题名', histDetail.slice(0, 200));
  // 「准备连接」那一行的值一行放得下：改用词时写成过「未发送 Wi‑Fi 信息」、换成「热点」时又写成过「未发送热点信息」，都折出一个字的尾巴，所以不带「信息」
  const stageValueLines = await page.eval(`(() => { const el = [...document.querySelectorAll('#ios *')].find((e) => e.children.length === 0 && e.textContent.includes('未发送热点')); if (!el) return null; const cs = getComputedStyle(el); return Math.round(el.getBoundingClientRect().height / (parseFloat(cs.lineHeight) || parseFloat(cs.fontSize) * 1.3)); })()`);
  check(stageValueLines === 1, '连接过程：「准备连接」那一行的值（+1.7 秒 · 未发送热点）一行放得下，不折出尾巴', String(stageValueLines));
  await click(`#ios [data-act="open-log"]`, '点「查看日志」');
  const histLog = await bText();
  check((await page.eval(`live.ui.castStack.at(-1)`)) === 'log' && histLog.includes('21:04:01.812') && histLog.includes('carplay.iap2.session_requested wifi=0 secured=0 channel=36') && histLog.includes('control_connect_timeout linked=1')
    && !histLog.includes('连接过程') && (await page.eval(`document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? ''`)).length > 0,
    '点「查看日志」进单独一页（不在原页面就地展开）：这一遍的每一条记录，钟点、相对秒数、原文', histLog.slice(0, 300));
  await click(`#ios [data-act="back"]`, '返回');
  await click(`#ios [data-act="copy-raw"]`, '复制本次原始记录');
  check((await text()).includes('已复制'), '复制后提示「已复制」');
  // 导出本次 / 导出全部 / 清空。
  // 一遍投屏的记录页：「复制本次原始记录」下面「导出本次记录」，文件名后面跟着那一遍开始的钟点
  const rawRows = await page.eval(`[...document.querySelectorAll('#ios [data-act="copy-raw"], #ios [data-act="export-cast"]')].map((b) => b.innerText.trim())`);
  check(eq(rawRows, ['复制本次原始记录', '导出本次记录']), '一遍投屏的记录页：「复制本次原始记录」下面有「导出本次记录」', JSON.stringify(rawRows));
  await sleep(2200);
  await click(`#ios [data-act="export-cast"]`, '「导出本次记录」');
  const castFile = await page.eval(`live.ui.toast ?? ''`);
  check(/castlink-diagnostics-\d{8}-\d{6}-cast-210400\.json/.test(castFile), '导出本次记录：文件名是导出时刻后面跟着那一遍开始的钟点（到秒）', castFile);
  // 详情 ›「连接诊断」里也有
  await load('preset=diagnostics-failed&speed=0');
  check((await page.eval(`document.querySelector('#ios [data-act="export-cast"]')?.innerText.trim() ?? ''`)) === '导出本次记录', '详情 ›「连接诊断」里也有「导出本次记录」');
  // 还在投、连接过程做了一半。样例里投着的那一遍连接过程是走完的，先把它后面几步换成没到，再看页面：「连接诊断」里
  // 做了一半的那一段、详情主屏「连接诊断」那一行的概要都写「进行中」（= CastCopy.inProgress）；记录列表里还在投的
  // 那一次是另一个词「正在投屏」（= CastCopy.historyInProgress）。这两个词在文案表里写成过同一个键，后一个盖掉
  // 前一个，前两处就成了「正在投屏」
  const halfway = [];
  for (const lang of ['zh', 'en']) {
    await load(`preset=diagnostics&speed=0&lang=${lang}`);
    await page.eval(`(() => {
      const sample = mockCasts;
      window.mockCasts = (app, L, lang) => sample(app, L, lang).map((c, i) => (i !== 2 ? c
        : { ...c, steps: c.steps.map((st, j) => (j < 12 ? st : { title: st.title, state: 'notReached' })) }));
      live.emit(); return 1;
    })()`);
    // 等重画：第三段不再写它做完的时刻（写成什么由下面那一项判）
    await soft(page.waitFor(`(() => { const value = [...document.querySelectorAll('#ios .hist-mark')][2]?.closest('.row').querySelector('.num')?.innerText;
      return value !== undefined && !value.startsWith('+'); })()`, { what: '「连接诊断」按改过的样例重画', timeout: 10000 }));
    const stages = await page.eval(`[...document.querySelectorAll('#ios .hist-mark')].map((mark) => { const r = mark.closest('.row');
      return [r.querySelector('.t')?.innerText.trim(), r.querySelector('.num')?.innerText.trim(), !!mark.querySelector('.spin')]; })`);
    await click(`#ios [data-act="back"]`, '从「连接诊断」回到详情主屏');
    halfway.push({ stages: stages.slice(2), summary: await page.eval(`document.querySelector('#ios [data-diagnostics-summary]')?.innerText.trim() ?? null`),
      inList: await page.eval(`copyOf(${JSON.stringify(lang)}).hist.historyInProgress ?? null`) });
  }
  check(eq(halfway, [
    { stages: [['配对验证', '进行中', true], ['传输画面', '未到达', false]], summary: '进行中', inList: '正在投屏' },
    { stages: [['Pairing and Verification', 'In progress', true], ['Picture', 'Not reached', false]], summary: 'In progress', inList: 'In progress' },
  ]), '还在投、连接过程做了一半：那一段带着转圈写「进行中」，详情主屏「连接诊断」那一行的概要也是「进行中」——不是记录列表里用的「正在投屏」', JSON.stringify(halfway));
  // 设置 › 诊断信息：导出全部诊断信息、红色的「清空诊断信息」
  await loadPreset('settings');
  const diagGroup = () => page.eval(`(() => { const g = document.querySelector('#ios .diagnostics-group'); if (!g) return null;
    const clear = g.querySelector('[data-act="clear-diag"]');
    // 破坏性的那一种红：拿一个写着 var(--red) 的字来比
    const probe = document.createElement('span'); probe.style.color = 'var(--red)'; g.appendChild(probe);
    const red = getComputedStyle(probe).color; probe.remove();
    // 两行的字从哪条线起（都带图标，要对齐）
    const starts = [...g.querySelectorAll('.row .t')].map((x) => Math.round(x.getBoundingClientRect().left));
    return { rows: [...g.querySelectorAll('.row')].map((r) => r.innerText.trim()), clearDisabled: clear?.disabled ?? null, clearIsRed: clear ? getComputedStyle(clear.querySelector('.t') ?? clear).color === red : null,
      icons: [...g.querySelectorAll('.row')].map((r) => !!r.querySelector('.tile svg')), aligned: starts.length === 2 && starts.every((x) => x === starts[0]),
      footer: g.querySelector('.gf')?.innerText.trim() ?? '' }; })()`);
  let diag = await diagGroup();
  check(!!diag && eq(diag.rows, ['导出全部诊断信息', '清空诊断信息']) && diag.clearDisabled === false && diag.clearIsRed === true && !diag.footer.includes('投屏时无法清空'),
    '设置 › 诊断信息：「导出全部诊断信息」、红色的「清空诊断信息」（没有「投屏记录」那一行）；没在投时清空点得了', JSON.stringify(diag));
  check(!!diag && eq(diag.icons, [true, true]) && diag.aligned === true, '设置 › 诊断信息：两行都带图标，字从同一条线起（清空那一行不顶着左边）', JSON.stringify(diag));
  await sleep(2200);
  await click(`#ios [data-act="export-diag"]`, '「导出全部诊断信息」');
  const allFile = await page.eval(`live.ui.toast ?? ''`);
  check(/castlink-diagnostics-\d{8}-\d{6}\.json/.test(allFile) && !allFile.includes('-cast-'), '导出全部：文件名只有导出时刻', allFile);
  // 清空先问一句：不要标题，一句话说清后果，红色的「清空」和「取消」；取消了什么都不删
  await click(`#ios [data-act="clear-diag"]`, '「清空诊断信息」');
  const diagClearSheet = await page.eval(`(() => { const s = document.querySelector('#ios .asheet'); return s ? { message: s.querySelector('.as-msg')?.innerText.trim(), buttons: [...s.querySelectorAll('button')].map((b) => b.innerText.trim()), red: s.querySelector('.as-btn.red')?.innerText.trim() } : null; })()`);
  check(!!diagClearSheet && diagClearSheet.message === '将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点和车机列表不受影响。' && eq(diagClearSheet.buttons, ['清空', '取消']) && diagClearSheet.red === '清空',
    '清空诊断信息：先问一句，说清后果和不受影响的几样（这个包的 MFi 证书不是用户导入的：不提证书）；红色的「清空」、「取消」', JSON.stringify(diagClearSheet));
  await click(`#ios [data-act="dialog-cancel"]`, '「取消」');
  // 记录在不在，到车机详情的「投屏记录」里看（设置页没有那个入口了）；看完回设置页
  const recentFromCar = async () => { await page.eval(`(() => { live.ui.tab = 'cast'; live.ui.detailFor = live.snap.receivers.rows[0]?.id ?? null; live.ui.castStack = ['session', 'recent-casts']; live.emit(); return 1; })()`); await sleep(250); };
  const backToSettings = async () => { await page.eval(`(() => { live.ui.tab = 'settings'; live.ui.castStack = []; live.ui.settingsStack = []; live.emit(); return 1; })()`); await sleep(250); };
  await recentFromCar();
  check((await bText()).includes('21:04 · 投屏内容未能开始'), '取消了：记录都还在', (await bText()).slice(0, 200));
  await backToSettings();
  const kept = () => page.eval(`JSON.stringify({ store: live.store, identity: live.snap.accessoryIdentity ?? null, cars: live.snap.receivers.rows.length })`);
  const keptBefore = await kept();
  await click(`#ios [data-act="clear-diag"]`, '「清空诊断信息」');
  await click(`#ios [data-act="dialog-diag-clear"]`, '确认框里的「清空」');
  check((await kept()) === keptBefore, '清空只动诊断记录：设置、存着的车机热点、证书、车机列表都不动', keptBefore.slice(0, 200));
  await recentFromCar();
  const clearedList = await bText();
  check(clearedList.includes('暂无投屏记录') && !clearedList.includes('21:04'), '清空之后：投屏记录是空的', clearedList.slice(0, 200));
  // 那一句里「不受影响」的几样：MFi 证书只在用户导入的那种包里列（= CastCopy.clearDiagnosticsMessage(mentionsCertificate:)）；
  // 带着证书的包、包里那一份用不了的包都不提
  const clearMessages = {};
  for (const preset of ['cert-imported', 'cert-missing-settings', 'cert-bundled', 'cert-broken-bundle-settings']) {
    await load(`preset=${preset}&speed=0`);
    await page.eval(`(() => { live.ui.dialog = { kind: 'diagClear' }; live.emit(); return 1; })()`);
    await sleep(150);
    clearMessages[preset] = await page.eval(`document.querySelector('#ios .asheet .as-msg')?.innerText.trim() ?? null`);
  }
  const withCert = '将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点、MFi 证书和车机列表不受影响。', withoutCert = '将删除全部投屏记录和诊断日志，无法恢复。设置、车机热点和车机列表不受影响。';
  check(eq(clearMessages, { 'cert-imported': withCert, 'cert-missing-settings': withCert, 'cert-bundled': withoutCert, 'cert-broken-bundle-settings': withoutCert }),
    '清空诊断信息那一句：要导入证书的包里把 MFi 证书列进不受影响的几样；带着证书的包里不提', JSON.stringify(clearMessages));
  await load('preset=cert-imported&lang=en&speed=0');
  await page.eval(`(() => { live.ui.dialog = { kind: 'diagClear' }; live.emit(); return 1; })()`);
  await sleep(150);
  const clearEnglish = [await page.eval(`document.querySelector('#ios .asheet .as-msg')?.innerText.trim() ?? null`)];
  await load('preset=cert-bundled&lang=en&speed=0');
  await page.eval(`(() => { live.ui.dialog = { kind: 'diagClear' }; live.emit(); return 1; })()`);
  await sleep(150);
  clearEnglish.push(await page.eval(`document.querySelector('#ios .asheet .as-msg')?.innerText.trim() ?? null`));
  check(eq(clearEnglish, ['All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, the MFi certificate, and the car list aren’t affected.',
    'All cast history and diagnostic logs will be deleted. This can’t be undone. Settings, car hotspots, and the car list aren’t affected.']), '英文那一句同样', JSON.stringify(clearEnglish));
  // 「实验功能」（放在二级页面；= SettingsView.experimentsEntrySection / ExperimentsPage）：
  // 设置页上只有一行，在「诊断信息」下面、「关于」上面，行尾写那一页里开着几个开关（默认开着的那一项也算；一个都没有不写）；
  // 点进去是各项——照 Experiments.all 的次序，
  // 一项一个开关（标题、下面一句说明接着「几时算数」）；几选一的那一种再点进去一层——正在试的表里现在没有这样的项
  // （原来唯一的一项「双指触摸的上报方式」已撤下：分别上报、合并上报都能缩放），画法拿一项自己摆的来看
  await loadPreset('settings');
  const experimentsEntry = () => page.eval(`(() => { const g = document.querySelector('#ios .experiments-entry'); if (!g) return null;
    const groups = [...document.querySelectorAll('#ios .content .group')];
    const header = (s) => s?.querySelector('.gh')?.innerText.trim() ?? null;
    return { rows: [...g.querySelectorAll('.row')].map((r) => r.querySelector('.t')?.innerText.trim()), value: g.querySelector('[data-experiments-on]')?.innerText.trim() ?? null,
      chevron: !!g.querySelector('.row svg.chev, .row .chev'), before: header(groups[groups.indexOf(g) - 1]), after: header(groups[groups.indexOf(g) + 1]),
      switchesOnThisPage: document.querySelectorAll('#ios .content [data-act="toggle-experiment"]').length }; })()`);
  let entry = await experimentsEntry();
  check(!!entry && eq(entry.rows, ['实验功能']) && entry.value === '已开启 1 项' && entry.chevron === true && entry.before === '诊断信息' && entry.after === '关于' && entry.switchesOnThisPage === 0,
    '设置页上「实验功能」只有一行：在「诊断信息」下面、「关于」上面，各项不摆在这一页；什么都没拨过时行尾是「已开启 1 项」（默认开着的那一项）', JSON.stringify(entry));
  await click(`#ios .experiments-entry .row`, '「实验功能」那一行');
  const readExperiments = () => page.eval(`(() => { const g = document.querySelector('#ios .experiments-group'); if (!g) return null;
    return { title: document.querySelector('#ios .nav-title')?.innerText.trim(), back: document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null, route: live.ui.settingsStack.at(-1),
      rows: [...g.querySelectorAll('.experiment-row')].map((r) => ({ title: r.querySelector('.t')?.innerText.trim(), note: r.querySelector('.s')?.innerText.trim() ?? null,
        on: r.querySelector('.switch') ? r.querySelector('.switch').getAttribute('aria-checked') === 'true' : null, value: r.querySelector('.trail, .choice-value')?.innerText.trim() ?? null,
        disabled: r.querySelector('.switch')?.disabled ?? false, off: r.classList.contains('experiment-off'),
        titleDimmed: r.querySelector('.t') ? Number(getComputedStyle(r.querySelector('.t')).opacity) < 1 : null })),
      footer: g.querySelector('.gf')?.innerText.trim() ?? '', stored: live.store.settings.experiments ?? null }; })()`);
  // 那一页是点了之后重画的：读到 null（还没画出来）就再等，两秒还没有才算没有
  const experiments = async () => {
    for (let waited = 0; ; waited += 50) { const seen = await readExperiments(); if (seen || waited >= 2000) return seen; await sleep(50); }
  };
  let exper = await experiments();
  check(!!exper && exper.title === '实验功能' && exper.back === '设置' && exper.route === 'experiments' && exper.rows.length === 6
    && exper.footer === '以下功能仍在测试，可能不稳定，也可能在后续版本中移除。更改过默认设置的项目会记入诊断信息。',
    '点进去是「实验功能」那一页：六项，页脚说还在测试、更改过默认设置的会记入诊断；返回是设置', JSON.stringify(exper).slice(0, 300));
  check(!!exper && eq(exper.rows.map((r) => r.title), ['画面积压时暂缓取帧', '无声时不发送声音数据', '屏幕圆角遮罩', '新的声音进度回报方式', '车机未激活时继续投屏', 'Siri 使用车机麦克风'])
    && eq(exper.rows.map((r) => r.on), [false, false, false, false, true, false]) && exper.rows.every((r) => r.value == null),
    '实验功能：次序照表；没拨过——六项都是开关，只有「车机未激活时继续投屏」默认开着，最后一项是「Siri 使用车机麦克风」（「Siri 使用手机麦克风」撤下了；「声音经车机蓝牙播放」并进了「投屏时传输声音」的「关」；「未发现车机时逐个地址查找」改成了首页的「扫描整个网段」）', JSON.stringify(exper?.rows.map((r) => [r.title, r.on, r.value])));
  check(!!exper && exper.rows.every((r) => r.note != null && /下次投屏时生效。$/.test(r.note))
    && exper.rows[0]?.note === '发往车机的画面积压时，暂缓向手机请求新帧，以减少卡顿和发热。下次投屏时生效。'
    && exper.rows.every((r) => r.disabled === false && r.off === false),
    '实验功能：每一项的说明后面接着「拨了之后几时算数」那一句', JSON.stringify(exper?.rows.map((r) => r.note?.slice(-12))));
  // 拨一个开关：当场记下、只记拨过的；再拨回去就从存档里拿掉
  await click(`#ios [data-act="toggle-experiment"][data-id="videoBackpressure"]`, '「画面积压时暂缓取帧」的开关');
  exper = await experiments();
  check(!!exper && exper.rows[0].on === true && eq(exper.stored, { videoBackpressure: 'on' }) && exper.rows.filter((r) => r.on === true).length === 2 && exper.route === 'experiments', '拨开一项：这一项开着（默认开的那一项照旧开着），存档里只记这一项，留在这一页', JSON.stringify(exper.stored));
  // 几选一的那一种（= ExperimentChoicePage 和「实验功能」页上它那一行；画法还留着，表里现在没有这样的项）：临时往表里加一项自己摆的
  // ——字没写的项标题拿标识顶着、各档拿档的词顶着、说明只剩「几时算数」那一句——看完拿掉。
  // 那一行和开关那几行一样标题下面带说明（只有标题和当前那一档时像一行现状，不像要点进去选的），右边是当前那一档；
  // 再点进去一层，各档一行、当前那一档打勾，页脚是说明和几时算数；选了当场跟着变，留在这一页
  await page.eval(`(() => { EXPERIMENTS.push({ id: 'sampleChoice', effect: 'nextCast', choices: ['first', 'second', 'third'] }); live.emit(); return 1; })()`);
  // 重画排在下一帧：等那一行真画出来再量
  await soft(page.waitFor(`document.querySelectorAll('#ios .experiments-group .experiment-row').length === 7`, { what: '自己摆的那一项画出来了', timeout: 10000 }));
  exper = await experiments();
  check(exper?.rows.length === 7 && exper.rows[6]?.title === 'sampleChoice' && exper.rows[6]?.on === null && exper.rows[6]?.value === 'first' && exper.rows[6]?.note === '下次投屏时生效。',
    '几选一的那一行：标题、右边当前那一档（没拨过是头一档），下面和开关那几行一样带说明', JSON.stringify(exper?.rows[6]));
  await click(`#ios .experiment-row[data-id="experiment:sampleChoice"]`, '几选一的那一行');
  const choicePage = () => page.eval(`(() => ({ title: document.querySelector('#ios .nav-title')?.innerText.trim(), back: document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null,
    options: [...document.querySelectorAll('#ios [data-act="choose-experiment"]')].map((r) => r.querySelector('.t').innerText.trim() + (r.querySelector('.trail') ? ' ✓' : '')),
    footer: document.querySelector('#ios .content .gf')?.innerText.trim() ?? '', stored: live.store.settings.experiments ?? null, stack: live.ui.settingsStack.join('>'),
    large: !!document.querySelector('#ios .nav-large'),
    // 各档的字是正文的颜色（不是强调色）；勾是强调色
    plainText: (() => { const t = document.querySelector('#ios [data-act="choose-experiment"] .t'); if (!t) return null;
      // 强调色是什么：在同一处放一个写着 var(--tint) 的字来比（变量是在界面那一层定的，放到 body 上取不到）
      const probe = document.createElement('span'); probe.style.color = 'var(--tint)'; t.parentElement.appendChild(probe);
      const tint = getComputedStyle(probe).color; probe.remove(); return getComputedStyle(t).color !== tint; })() }))()`);
  let choice = await choicePage();
  // 推进来的页面都是小标题（= inlineNavigationTitle()）。这一页在 SwiftUI 那头漏过：大标题压在头一档那一行上（模拟器截图上看到的）
  check(choice.large === false, '几选一的那一页是小标题，没有大标题', JSON.stringify(choice.large));
  check(choice.plainText === true, '几选一的那一页：各档的字是正文的颜色，不是强调色（只有勾是）', JSON.stringify(choice.plainText));
  check(choice.title === 'sampleChoice' && choice.back === '实验功能' && choice.stack === 'experiments>experiment:sampleChoice' && eq(choice.options, ['first ✓', 'second', 'third'])
    && choice.footer === '下次投屏时生效。',
    '几选一的那一项再点进去一层：三档各一行、头一档打勾，页脚是说明和几时算数；返回是「实验功能」', JSON.stringify(choice));
  await click(`#ios [data-act="choose-experiment"][data-option="second"]`, '选第二档');
  choice = await choicePage();
  check(eq(choice.options, ['first', 'second ✓', 'third']) && eq(choice.stored, { videoBackpressure: 'on', sampleChoice: 'second' }) && choice.stack === 'experiments>experiment:sampleChoice', '选了当场跟着变、记下，留在这一页', JSON.stringify(choice));
  await click(`#ios [data-act="back"]`, '返回「实验功能」');
  check((await experiments())?.rows[6]?.value === 'second', '回到「实验功能」：那一行右边是选的那一档', JSON.stringify((await experiments())?.rows[6]));
  await click(`#ios [data-act="back"]`, '返回设置');
  entry = await experimentsEntry();
  check(entry.value === '已开启 3 项', '回到设置：那一行行尾写「已开启 3 项」（拨开的开关、默认开着的那一项、选了别的档的几选一各算一项）', JSON.stringify(entry));
  await click(`#ios .experiments-entry .row`, '再进「实验功能」');
  await click(`#ios [data-act="toggle-experiment"][data-id="videoBackpressure"]`, '把开关拨回去');
  await click(`#ios .experiment-row[data-id="experiment:sampleChoice"]`, '几选一的那一行');
  await click(`#ios [data-act="choose-experiment"][data-option="first"]`, '选回头一档');
  check(eq((await choicePage()).stored, {}), '都拨回默认：存档里不留', JSON.stringify((await choicePage()).stored));
  await click(`#ios [data-act="back"]`, '返回「实验功能」');
  await click(`#ios [data-act="back"]`, '返回设置');
  check((await experimentsEntry()).value === '已开启 1 项', '都拨回默认：设置页那一行行尾回到「已开启 1 项」（默认开着的那一项）', JSON.stringify(await experimentsEntry()));
  // 自己摆的那一项拿掉：表回到正在试的那六项（先拿掉、再进那一页——那一页是进去的时候照表画的）
  await page.eval(`(() => { EXPERIMENTS.pop(); live.emit(); return 1; })()`);
  await click(`#ios .experiments-entry .row`, '再进「实验功能」');
  await soft(page.waitFor(`document.querySelectorAll('#ios .experiments-group .experiment-row').length === 6`, { what: '自己摆的那一项拿掉之后那一页照表重画了', timeout: 10000 }));
  exper = await experiments();
  check(exper?.rows.length === 6 && eq(exper.rows.map((r) => r.on), [false, false, false, false, true, false]) && exper.rows.every((r) => r.value == null), '自己摆的那一项拿掉之后：还是那六个开关', JSON.stringify(exper?.rows.map((r) => [r.title, r.on, r.value])));
  // 「Siri 使用车机麦克风」靠投屏的声音（= CastPresentation.experimentRows 里置灰的那一种）：「投屏时传输声音」关着时这一行置灰——
  // 标题、说明、开关都灰着，开关照存着的值画、拨不动，说明整句换成为什么用不了；别的项照常。声音开回来就恢复
  const siriRow = async () => (await experiments())?.rows.find((r) => r.title === 'Siri 使用车机麦克风' || r.title === 'Use Car Microphone for Siri') ?? null;
  await loadPreset('experiments');
  let siri = await siriRow();
  check(eq(siri, { title: 'Siri 使用车机麦克风', note: '将车机麦克风声音传给手机，并经车机播放 Siri 回复。车机未声明支持时仍会尝试，无声音输入时将自动停止。下次投屏时生效。', on: false, value: null, disabled: false, off: false, titleDimmed: false }),
    '「Siri 使用车机麦克风」：默认关，说明后面接「下次投屏时生效。」；「投屏时传输声音」开着时照常能拨', JSON.stringify(siri));
  await click(`#ios [data-act="toggle-experiment"][data-id="siriCarMic"]`, '「Siri 使用车机麦克风」的开关');
  const siriOn = [(await siriRow())?.on, await page.eval(`live.store.settings.experiments`)];
  await loadPreset('experiments-audio-off');
  siri = await siriRow();
  const othersOff = (await experiments())?.rows.filter((r) => r.title !== 'Siri 使用车机麦克风').every((r) => r.disabled === false && r.off === false && r.titleDimmed === false);
  await page.eval(`document.querySelector('#ios [data-act="toggle-experiment"][data-id="siriCarMic"]')?.click()`);
  await page.eval(`live.act('toggle-experiment', { id: 'siriCarMic' }, copyOf('zh'))`);
  await sleep(200);
  check(eq(siriOn, [true, { siriCarMic: 'on' }]) && eq(siri, { title: 'Siri 使用车机麦克风', note: '需先开启「投屏时传输声音」。', on: false, value: null, disabled: true, off: true, titleDimmed: true })
    && othersOff === true && eq(await page.eval(`live.store.settings.experiments ?? {}`), {}) && (await siriRow())?.on === false,
    '「投屏时传输声音」关着：「Siri 使用车机麦克风」置灰（标题、说明、开关），说明换成「需先开启「投屏时传输声音」。」，拨不动；别的项照常', JSON.stringify([siriOn, siri, othersOff]));
  // 先开了这一项、再把声音关掉：开关照存着的值画（开着），灰着；声音开回来就又能拨，说明也回来
  await page.eval(`(() => { live.updateSettings({ ...live.snap.settings, sendsAudio: true, experiments: { siriCarMic: 'on' } }); live.updateSettings({ ...live.snap.settings, sendsAudio: false }); live.emit(); return 1; })()`);
  await sleep(250);
  const siriKept = await siriRow();
  await page.eval(`(() => { live.updateSettings({ ...live.snap.settings, sendsAudio: true }); live.emit(); return 1; })()`);
  await sleep(250);
  const siriBack = await siriRow();
  check(eq([siriKept?.on, siriKept?.disabled, siriKept?.off, siriKept?.note], [true, true, true, '需先开启「投屏时传输声音」。'])
    && eq([siriBack?.on, siriBack?.disabled, siriBack?.off, /下次投屏时生效。$/.test(siriBack?.note ?? '')], [true, false, false, true]),
    '开着这一项时把声音关掉：开关照存着的值画（开着）、灰着；声音开回来就恢复', JSON.stringify([siriKept, siriBack]));
  await load('preset=experiments-audio-off&lang=en');
  const siriEn = await siriRow();
  check(siriEn?.title === 'Use Car Microphone for Siri' && siriEn.note === 'Turn on Send Audio to Car first.' && siriEn.disabled === true,
    '英文：Use Car Microphone for Siri，置灰时 Turn on Send Audio to Car first.', JSON.stringify(siriEn));
  // 原型里那张表和源码里的表逐项对（有哪几项、次序、默认开还是关、几时算数、几选一的各档）：源码加一项、撤一项、改了默认，
  // 原型没跟上，这一项就红。画法不在这里对
  const experimentsSource = readFileSync(join(root, 'Sources/AppCore/Experiments.swift'), 'utf8');
  const tableText = /public static let all: \[Experiment\] = \[([\s\S]*?)\n    \]/.exec(experimentsSource)?.[1] ?? '';
  const swiftTable = [...tableText.matchAll(/Experiment\(\s*(\w+)\s*,([^\n]*?)effect:\s*\.(\w+)\s*\)/g)].map((m) => {
    const id = new RegExp(`public static let ${m[1]} = "([^"]+)"`).exec(experimentsSource)?.[1] ?? null;
    const choices = /choices:\s*\[([^\]]*)\]/.exec(m[2])?.[1].split(',').map((c) => c.trim().replace(/^"|"$/g, '')) ?? null;
    return { id, defaultOn: /defaultOn:\s*true/.test(m[2]), effect: m[3], choices };
  });
  const protoTable = JSON.parse(await page.eval(`JSON.stringify(EXPERIMENTS.map((x) => ({ id: x.id, defaultOn: !!x.defaultOn, effect: x.effect, choices: x.choices ?? null })))`));
  const tableRows = (tableText.match(/Experiment\(/g) ?? []).length;
  check(swiftTable.length > 0 && swiftTable.length === tableRows && swiftTable.every((x) => x.id) && eq(protoTable, swiftTable),
    `实验功能：原型里那张表和源码里的表逐项一样（${swiftTable.length} 项：标识、次序、默认开还是关、几时算数）`, JSON.stringify([protoTable, swiftTable]));
  // 默认开着的那一项（「车机未激活时继续投屏」，= Experiment 的 defaultOn）：拨关记一个「关」，那一页一个开着的都没有、设置页
  // 那一行行尾不写；拨回去就从存档里拿掉
  await click(`#ios [data-act="toggle-experiment"][data-id="ignoreActivation"]`, '「车机未激活时继续投屏」的开关（拨关）');
  exper = await experiments();
  const offStored = exper?.stored, offRow = exper?.rows[4]?.on;
  await click(`#ios [data-act="back"]`, '返回设置');
  const offEntry = (await experimentsEntry()).value;
  await click(`#ios .experiments-entry .row`, '再进「实验功能」');
  await click(`#ios [data-act="toggle-experiment"][data-id="ignoreActivation"]`, '「车机未激活时继续投屏」的开关（拨回去）');
  exper = await experiments();
  check(eq(offStored, { ignoreActivation: 'off' }) && offRow === false && offEntry === null && eq(exper?.stored, {}) && exper?.rows[4]?.on === true,
    '默认开着的那一项：拨关记「关」，那一页一个开着的都没有、设置页那一行行尾不写；拨回去存档里不留', JSON.stringify([offStored, offRow, offEntry, exper?.stored]));
  await click(`#ios [data-act="back"]`, '返回设置');
  // 行尾的数和点进去那一页对得上（= CastPresentation.experimentsEntry）：那一页里开着几个开关就写几，默认开着的那一项也算。
  // 只数「额外打开的」的话，再拨开三项时那一页开着 4 个、行尾却写「已开启 3 项」。从设置页重新进（上面几项换过语言、关过声音）
  await loadPreset('settings');
  const countAtDefault = (await experimentsEntry()).value;
  const threeMore = ['quietWhenSilent', 'cornerMasks', 'audioFeedbackV2'];
  await click(`#ios .experiments-entry .row`, '再进「实验功能」');
  for (const id of threeMore) await click(`#ios [data-act="toggle-experiment"][data-id="${id}"]`, `拨开 ${id}`);
  exper = await experiments();
  const drawnOn = exper?.rows.filter((r) => r.on === true).length;
  await click(`#ios [data-act="back"]`, '返回设置');
  const countWithThreeMore = (await experimentsEntry()).value;
  await click(`#ios .experiments-entry .row`, '再进「实验功能」');
  for (const id of threeMore) await click(`#ios [data-act="toggle-experiment"][data-id="${id}"]`, `拨回 ${id}`);
  const putBack = (await experiments())?.stored;
  await click(`#ios [data-act="back"]`, '返回设置');
  check(countAtDefault === '已开启 1 项' && drawnOn === 4 && countWithThreeMore === '已开启 4 项' && eq(putBack, {}),
    '设置页那一行行尾的数和点进去那一页对得上：什么都没拨过是「已开启 1 项」；再拨开三项，那一页开着 4 个、行尾「已开启 4 项」', JSON.stringify([countAtDefault, drawnOn, countWithThreeMore, putBack]));
  // 正投着不让清：这一遍开头的记录没了，剩下半截读不了。按钮灰着，页脚多一句
  await loadPreset('streaming');
  await click(`#ios .tab[data-act="tab"][data-id="settings"]`, '设置标签');
  diag = await diagGroup();
  check(!!diag && diag.clearDisabled === true && diag.footer.includes('投屏时无法清空。') && diag.footer.includes('可通过系统分享发送给开发者'),
    '正投着：「清空诊断信息」点不了，页脚多一句「投屏时无法清空。」', JSON.stringify(diag));
  await click(`#ios [data-act="clear-diag"]`, '灰着的「清空诊断信息」（点了没反应）');
  check((await page.eval(`live.ui.dialog == null`)) === true, '灰着的时候点了不弹确认框');
  // App 先让手机重新连了一次 Wi‑Fi 手机才来；出过画面之后车载界面断开两次、第二次到点没回来（= CastHistory）
  await loadPreset('recent-casts');
  check((await bText()).includes('19:31 · 车载界面断开后未能重新连接'), '投屏记录：到点没回来的那一遍写原因', (await bText()).slice(0, 300));
  await click(`#ios [data-act="cast-open"][data-id="4"]`, '点开车载界面断开过的那一次');
  const droppedCast = await bText();
  check(['+5.2 秒 · 已重新连接 Wi‑Fi 一次', '车载界面断开', '2 次', '车载界面断开后未能重新连接'].every((t) => droppedCast.includes(t))
    && /网络断开\s*1 次\s*车载界面断开\s*2 次/.test(droppedCast),
    '详情：手机连接那一段写上 App 已重新连接 Wi‑Fi 一次，投屏那几行数网络断开、车载界面断开了几次（网络在前）', droppedCast.slice(0, 400));
  // 整个页面（手机画面、模拟控制、说明）都没有口语
  const pageWords = [];
  for (const preset of ['list', 'home-casting', 'streaming', 'fail-format', 'settings', 'recent-casts', 'cast-detail']) {
    await load(`preset=${preset}`);
    const hit = await page.eval(`(document.body.innerText.match(/谈不拢|回乱码|没在听|老是断|等你|出了点|看看|试试|出画面|接收端|握手/g) || []).join('、')`);
    if (hit) pageWords.push(`${preset}：${hit}`);
  }
  check(pageWords.length === 0, '整页（含模拟控制与说明）没有口语与内部名词', pageWords.join('；'));
  // 声音（字段已在主干）：设置里「投屏时传输声音」一直在；「声音延迟」不放——字段在，可还没有哪一路声音读它（= SettingsView）
  await load('preset=settings');
  check((await text()).includes('投屏时传输声音') && !(await text()).includes('声音延迟'), '设置：声音一组一直在；没有消费方的「声音延迟」不放（原则第 1 条）');
  // 这一组只有这一个开关（= CastPresentation.audioSetting）：实验功能里的
  // 「声音经车机蓝牙播放」撤下，它做的事并进这个开关的「关」。开关画的是设置里的值、一直点得了；页脚说清「关」是什么、几时算数
  const audioFooterZh = '关闭后投屏不传输声音，手机的声音（包括 Siri 与通话）仍由手机自行播放，已连接车机蓝牙时经车机蓝牙播放；开始投屏时会请车机切换到蓝牙音乐，以便使用方向盘的切歌按键。更改将于下次投屏时生效。';
  const audioSetting = () => page.eval(`(() => { const g = document.querySelector('#ios .audio-setting-group'); if (!g) return null; const sw = g.querySelector('.switch');
    return { sub: g.querySelector('.rt .s')?.innerText.trim() ?? null, on: sw.classList.contains('on'), disabled: sw.disabled, footer: g.querySelector('.gf')?.innerText.trim() ?? '', stored: live.snap.settings.sendsAudio,
      session: !!live.snap.session, audio: live.snap.session?.audio ?? null }; })()`);
  const flipAudio = async () => { await page.eval(`(() => { document.querySelector('#ios .audio-setting-group .switch').click(); return 1; })()`); await sleep(300); return audioSetting(); };
  let audioRow = await audioSetting();
  check(!!audioRow && audioRow.sub === null && audioRow.on === true && audioRow.disabled === false && audioRow.footer === audioFooterZh
    && !audioRow.footer.includes('实验功能') && !audioRow.footer.includes('立即生效'),
    '设置 › 声音：只有「投屏时传输声音」一个开关，平常开着、点得了；页脚说关了投屏不传声音、手机的声音照它自己的去向走、下次投屏生效', JSON.stringify(audioRow));
  audioRow = await flipAudio();
  check(!!audioRow && audioRow.on === false && audioRow.stored === false && audioRow.disabled === false && audioRow.footer === audioFooterZh, '没在投的时候拨关：当场存下，页脚还是那一句（没有「本次投屏」那一句）', JSON.stringify(audioRow));
  audioRow = await flipAudio();
  check(!!audioRow && audioRow.on === true && audioRow.stored === true, '再拨回开', JSON.stringify(audioRow));
  check(!(await page.eval(`document.querySelector('#ios').innerText`)).includes('声音经车机蓝牙播放'), '设置页上不再有「声音经车机蓝牙播放」');
  // 投着的时候拨（= CastPresentation.audioSetting(_ snapshot:)）：下次投屏才算数，这一次投屏照开投时的走——快照里的声音不变；
  // 开关画的是拨成的值，页脚后面接一句「本次投屏仍按开始时的设置进行。」。停了之后只剩平常那一句；再投的那一次才照新值
  const toAudioSettings = () => page.eval(`(() => { live.ui.tab = 'settings'; live.ui.settingsStack = []; live.emit(); return 1; })()`);
  await load('preset=preview-home&speed=0');
  await toAudioSettings();
  await sleep(300);
  const audioBeforeFlip = await audioSetting();
  audioRow = await flipAudio();
  check(!!audioBeforeFlip && audioBeforeFlip.session === true && audioBeforeFlip.audio !== 'off:leftToPhone' && !!audioRow && audioRow.session === true && audioRow.on === false && audioRow.stored === false
    && audioRow.audio === audioBeforeFlip.audio && audioRow.footer === audioFooterZh + '本次投屏仍按开始时的设置进行。',
    '开着起的投屏、投着的时候拨关：这一次投屏的声音不变，开关画成关；页脚后面说本次投屏仍按开始时的设置进行', JSON.stringify([audioBeforeFlip, audioRow]));
  await page.eval(`(() => { live.stopCasting(); live.advance(800); live.ui.tab = 'settings'; live.emit(); return 1; })()`);
  await sleep(300);
  audioRow = await audioSetting();
  check(!!audioRow && audioRow.session === false && audioRow.on === false && audioRow.footer === audioFooterZh, '停了之后：照设置里的画，不再带「本次投屏」那一句', JSON.stringify(audioRow));
  await page.eval(`(() => { const r = live.snap.receivers.rows.find((x) => x.peer.identity === 'HU-0001'); live.cast(r); live.advance(3000); live.ui.castStack = []; live.ui.tab = 'settings'; live.emit(); return 1; })()`);
  await sleep(300);
  audioRow = await audioSetting();
  check(!!audioRow && audioRow.session === true && audioRow.audio === 'off:leftToPhone' && audioRow.on === false && audioRow.footer === audioFooterZh,
    '关着起的投屏：这一次的声音是「留给手机」（off:leftToPhone），页脚只有平常那一句', JSON.stringify(audioRow));
  audioRow = await flipAudio();
  check(!!audioRow && audioRow.session === true && audioRow.audio === 'off:leftToPhone' && audioRow.on === true && audioRow.stored === true
    && audioRow.footer === audioFooterZh + '本次投屏仍按开始时的设置进行。',
    '关着起的投屏、投着的时候拨开：这一次还是不传声音，开关画成开；页脚后面说本次投屏仍按开始时的设置进行', JSON.stringify(audioRow));
  // 画面起来了、手机却一路声音都没开（= SourceActivity.phoneWithholdsAudio → SessionAudio.off(.phoneSendsNone)；实车上见过：开着
  // 「投屏时传输声音」，首页一直「暂无声音」，声音其实留在蓝牙上）：首页三行实时数的声音那一行、
  // 「连接诊断」里的「声音」都说「未传输（手机未向投屏提供声音）」，不说「暂无声音」；手机开了声音就回到平常
  await load('preset=preview-home&speed=0');
  const audioWords = () => page.eval(`(() => ({ state: live.snap.session?.audio ?? null, stat: document.querySelector('#ios [data-stat="audio"]')?.innerText.trim() ?? null }))()`);
  const audioUsual = await audioWords();
  await page.eval(`(() => { live.world.phoneWithholdsAudio = true; live.emit(); return 1; })()`);
  await sleep(300);
  const audioWithheld = await audioWords();
  check(audioUsual.state === 'playing' && audioUsual.stat === '48 kHz · 有声' && audioWithheld.state === 'off:phoneSendsNone' && audioWithheld.stat === '未传输（手机未向投屏提供声音）',
    '手机一路声音都没开：首页声音那一行说「未传输（手机未向投屏提供声音）」，不说「暂无声音」', JSON.stringify([audioUsual, audioWithheld]));
  await page.eval(`(() => { live.ui.tab = 'cast'; live.ui.castStack = ['session', 'diagnostics']; live.emit(); return 1; })()`);
  await sleep(300);
  check((await text()).includes('未传输（手机未向投屏提供声音）') && !(await text()).includes('暂无声音'), '手机一路声音都没开：「连接诊断」里的「声音」也是这一句', (await text()).slice(0, 200));
  await page.eval(`(() => { live.world.phoneWithholdsAudio = false; live.ui.castStack = []; live.emit(); return 1; })()`);
  await sleep(300);
  check((await audioWords()).state === 'playing' && (await audioWords()).stat === '48 kHz · 有声', '手机开了声音：回到平常', JSON.stringify(await audioWords()));
  // 两种状态（presence、origin）：车机切到别的界面不当错误；扫描发现的车机按地址列出
  await load('preset=car-away');
  check((await text()).includes('车机已切换到其他界面') && (await text()).includes('在车机上再次打开投屏应用后，画面将自动恢复'), '车机切到别的界面：说明白、不当错误（切回后要在车机上再次打开投屏应用）');
  await load('preset=probed-car');
  check((await text()).includes('车机（192.168.43.1）'), '只有扫描发现的那一台时，按地址称呼它');
  // 扫描到的车机名下什么都存不下（= ReceiverInterfaceSize.isKept / CastPresentation.keepsSettings(of:)）：详情「车载界面」那一组
  // 的两行——车机热点、屏幕 DPI——置灰、点不进去（点进去改了也不会变），页脚那一句照旧说为什么。同一种
  // 协议里别的没有身份的车机存的不拿给它看；绕过那几行直接去存也存不进。别的车机那两行照常能点
  await load('preset=probed-car');
  await page.eval(`(() => { live.store.dpi = { 'easyconn.reverse': 160 };
    live.store.wifis = { 'easyconn.reverse': { name: 'Other-AP', password: 'other-pass-1' } }; live.emit(); return 1; })()`);
  await click(`#ios .content .home-row[data-id*="192.168.43.1:"]`, '扫描到的那台车进详情');
  await sleep(500);
  const carRows = () => page.eval(`(() => {
    const g = [...document.querySelectorAll('#ios .content section.group')].find((x) => x.querySelector('[data-act="open-size"]'));
    if (!g) return null;
    const one = (act) => { const r = g.querySelector('[data-act="' + act + '"]'); return r ? [r.disabled, r.querySelector('.trail')?.innerText.trim() ?? ''] : null; };
    return { wifi: one('open-wifi'), dpi: one('open-size'), rows: g.querySelectorAll('.row').length, footer: g.querySelector('.gf')?.innerText ?? '' };
  })()`);
  const scannedRows = await carRows();
  check(!!scannedRows && eq([scannedRows.wifi, scannedRows.dpi, scannedRows.rows], [[true, '未设置'], [true, '自动'], 2])
    && scannedRows.footer.startsWith('扫描发现的车机无法识别身份，按车机保存的设置对其不生效。'),
    '扫描到的车机：详情里车机热点、屏幕 DPI 两行置灰，写的是没配过的样子（不是别的车机存的），页脚说为什么', JSON.stringify(scannedRows));
  const scannedTaps = await page.eval(`(() => {
    const where = () => JSON.stringify([live.ui.castStack, live.ui.sheet ?? null]), before = where();
    for (const act of ['open-wifi', 'open-size']) document.querySelector('#ios .content [data-act="' + act + '"]')?.click();
    return [before, where()];
  })()`);
  check(scannedTaps[0] === scannedTaps[1], '扫描到的车机：那两行点了没有反应——不进下一页、不弹表单', JSON.stringify(scannedTaps));
  const scannedStores = await page.eval(`(() => {
    const key = 'easyconn.reverse|(scanned)', zh = copyOf('zh');
    live.act('open-wifi', { id: key, name: '车机（192.168.43.1）' }, zh); live.ui.wifiForm = { name: 'Scanned-AP', password: 'scanned-pass-1' }; live.act('wifi-save', {}, zh);
    live.ui.sizeFor = key; live.ui.castStack.push('interface-size'); live.act('pick-dpi', { id: '160' }, zh);
    live.emit();
    return [live.store.dpi, live.store.wifis].map((kept) => Object.keys(kept ?? {}).join(','));
  })()`);
  await sleep(300);
  check(eq(scannedStores, ['easyconn.reverse', 'easyconn.reverse']) && eq((await carRows())?.dpi, [true, '自动']) && eq((await carRows())?.wifi, [true, '未设置']),
    '扫描到的车机：绕过那几行直接去存，也存不进它名下，那几行不变', JSON.stringify([scannedStores, await carRows()]));
  // 通向那张存不下的表单的另外几个入口也不给（= needsWiFi / fixingWiFi / offersWiFiSettings 里的 keepsSettings）：这一路要带
  // 热点、它名下又没存过时不先叫它「设置车机热点」，直接「开始投屏」；投它失败了——原因是改热点管用的那几种也一样——
  // 首页那一行和详情都只留「重试」
  await load('preset=probed-car');
  await page.eval(`(() => { live.world.addresses = 'wifi'; live.refreshLocalAddresses(); live.emit(); return 1; })()`);
  await sleep(300);
  const scannedActs = () => page.eval(`(() => {
    const g = document.querySelector('#ios .content .home-row[data-id*="192.168.43.1:"]')?.closest('section');
    return { needsHotspot: castsOverWiFiB(live), home: g ? g.innerText.replace(/\\n/g, ' | ') : null,
      acts: [...document.querySelectorAll('#ios .content [data-act]')].filter((e) => !e.disabled).map((e) => e.dataset.act).filter((a) => /wifi|retry|cast-pick/.test(a)) };
  })()`);
  const scannedIdle = await scannedActs();
  check(scannedIdle.needsHotspot === true && eq(scannedIdle.acts, ['cast-pick']) && !/设置车机热点/.test(scannedIdle.home ?? ''),
    '扫描到的车机：这一路要带热点、它名下没存过，也不先叫它「设置车机热点」——直接「开始投屏」', JSON.stringify(scannedIdle));
  await page.eval(`(() => { live.cast(live.snap.receivers.rows.find((r) => r.peer.origin === 'probed')); live.advance(5000); live.emit(); return 1; })()`);
  await sleep(300);
  const scannedFailed = [];
  for (const reason of ['receiverUnreachable', 'phoneDidNotConnect', 'wifiCredentialsFailed']) {
    await page.eval(`(() => { live.snap.lastFailure = { ...live.snap.lastFailure, reason: '${reason}' }; live.ui.castStack = []; live.ui.detailFor = null; live.emit(); return 1; })()`);
    await sleep(300);
    const atHome = await scannedActs();
    await page.eval(`document.querySelector('#ios .content .home-row[data-id*="192.168.43.1:"]')?.click()`);
    await sleep(400);
    scannedFailed.push([reason, atHome.acts, (await scannedActs()).acts]);
  }
  check(eq(scannedFailed, ['receiverUnreachable', 'phoneDidNotConnect', 'wifiCredentialsFailed'].map((reason) => [reason, ['retry'], ['retry']])),
    '扫描到的车机：投它失败了，首页那一行和详情都只留「重试」，不给「设置 / 修改车机热点」', JSON.stringify(scannedFailed));
  // 探测到的那一台没连成，「请确认手机连接的是车机热点，或使用「手动连接」。」只在说得通的时候说（= CastPresentation.failure）：
  // 没成在建连接、握手那两步，原因是连不上、没应答、数据不合协议、连接断了；别的和报到的车机一个说法
  const probedSaid = await page.eval(`(() => {
    const L = copyOf('zh'), probed = { id: '192.168.43.1:10930', name: '192.168.43.1', sinkID: 'easyconn.reverse', origin: 'probed' };
    const announced = { id: '192.168.43.1:10930', name: '我的车', sinkID: 'easyconn.reverse', identity: 'HU-0001', origin: 'announced' };
    const say = (reason, stage, peer) => failureView({ stage, reason, detail: '' }, peer, L).suggestion;
    return [['receiverUnreachable', 'link'], ['receiverNotResponding', 'link'], ['connectionLost', 'handshake'], ['protocolViolation', 'handshake'],
      ['receiverDidNotCallBack', 'link'], ['identityUnreadable', 'media'], ['localPortInUse', 'link'], ['phoneDidNotConnect', 'media'], ['connectionLost', 'media'],
      ['rejectedByReceiver', 'handshake'], ['protocolViolation', 'negotiation']]
      .map(([reason, stage]) => [say(reason, stage, probed) === L.notCastableHow, say(reason, stage, probed) === say(reason, stage, announced)]);
  })()`);
  check(eq(probedSaid, [[true, false], [true, false], [true, false], [true, false], [false, true], [false, true], [false, true], [false, true], [false, true], [false, true], [false, true]]),
    '探测到的那一台没连成：连不上、没应答、数据不合协议、连接断了而且还在建连接 / 握手那两步的，建议是看热点或手动连接；别的（车机答应了邀请没连回来、读不出证书、端口被占、手机没连上车载界面、出过画面之后断的、被拒、过了握手才出的事）和报到的车机一个说法',
    JSON.stringify(probedSaid));
  await load('preset=list&speed=0');
  await click(`#ios .content .home-row[data-id*="192.168.43.77"]`, '有身份的那台车进详情');
  await sleep(500);
  const knownRows = await carRows();
  check(!!knownRows && eq([knownRows.wifi?.[0], knownRows.dpi?.[0], knownRows.rows], [false, false, 2]) && !knownRows.footer.includes('扫描发现的车机'),
    '别的车机：那两行照常能点，页脚没有那一句', JSON.stringify(knownRows));
  // 「扫描整个网段」只有一个按钮：点一下就扫整个网段（16 个一批带进度、可以停），没有先扫一小圈、没找到再点一下的那一步；
  // 不点不扫；停了按钮照旧；扫完没找到是「未扫描到车机。」，按钮照旧，再点又是一遍。场景：手机连着别的 Wi‑Fi、一台车机都没
  // 找到（net-search-wifi）
  const scanSteps = await page.eval(`(() => {
    const zh = copyOf('zh'), p = new Proto(); p.applyPreset('net-search-wifi');
    const seen = [], state = () => JSON.stringify(p.ui.scan ?? null);
    // 「一直是这样」每 5 秒看一眼：中间自己扫过一遍又停下的，只看最后那一刻看不出来
    const stays = (ms, want) => { let same = true; for (let t = 0; t < ms; t += 5000) { p.advance(5000); same = same && state() === want; } return same; };
    seen.push(stays(60000, 'null'));
    p.act('scan', {}, zh); seen.push(state()); p.advance(1000); seen.push(state()); p.advance(1000); seen.push(state());
    p.act('scan', {}, zh); seen.push(state());
    p.act('scan-stop', {}, zh); seen.push(state()); seen.push(stays(120000, 'null'));
    p.act('scan', {}, zh); p.advance(15500); seen.push(state()); p.advance(1000); seen.push(state());
    seen.push(stays(120000, '"nothing"'));
    p.act('scan', {}, zh); seen.push(state());
    return seen;
  })()`);
  check(JSON.stringify(scanSteps) === JSON.stringify([true, '{"tried":0,"total":253}', '{"tried":16,"total":253}', '{"tried":32,"total":253}', '{"tried":32,"total":253}',
    'null', true, '{"tried":240,"total":253}', '"nothing"', true, '{"tried":0,"total":253}']),
    '「扫描整个网段」：不点不扫；点一下就是整个网段，16 个一批带进度；正扫着再点不另起；停了、扫完没找到都不自己再扫，再点又是一遍', JSON.stringify(scanSteps));
  // 手机连着车机的热点、车机上的投屏应用开着却没被发现（net-no-car 里把车机的口开起来、不让它广播）：头一批就找到，它当场进
  // 清单；这一遍接着扫完，扫着的时候那一组还摆着（要停得下来），扫完那一组收起
  const scanFinds = await page.eval(`(() => {
    const zh = copyOf('zh'), p = new Proto(); p.applyPreset('net-search-wifi');
    p.world.addresses = 'wifi'; p.refreshLocalAddresses(); p.world.cars.headunit.online = true;
    const listed = () => p.snap.receivers.rows.filter((r) => r.peer.origin === 'probed').length, seen = [];
    p.act('scan', {}, zh); seen.push([listed(), JSON.stringify(p.ui.scan ?? null)]);
    p.advance(1000); seen.push([listed(), JSON.stringify(p.ui.scan ?? null)]);
    p.advance(16000); seen.push([listed(), JSON.stringify(p.ui.scan ?? null)]);
    return seen;
  })()`);
  check(JSON.stringify(scanFinds) === JSON.stringify([[0, '{"tried":0,"total":253}'], [1, '{"tried":16,"total":253}'], [1, 'null']]),
    '「扫描整个网段」：车机在多半在的那个地址上，头一批就找到、当场进清单，这一遍接着扫完', JSON.stringify(scanFinds));
  // 手机只开着个人热点（没连 Wi‑Fi）：不给按钮；万一叫到也不扫
  const scanHotspotOnly = await page.eval(`(() => {
    const zh = copyOf('zh'), p = new Proto(); p.applyPreset('searching-long');
    p.act('scan', {}, zh); p.advance(1100);
    return [p.currentAddresses().map((a) => a.interfaceName).join(','), JSON.stringify(p.ui.scan ?? null)];
  })()`);
  await load('preset=searching-long&speed=0');
  await sleep(300);
  const scanGroupWithoutWiFi = await page.eval(`!!document.querySelector('#ios .scan-group')`);
  check(JSON.stringify(scanHotspotOnly) === JSON.stringify(['bridge100', 'null']) && scanGroupWithoutWiFi === false,
    '「扫描整个网段」：手机没连着 Wi‑Fi（只开着个人热点）时首页不给这个按钮，也不扫', JSON.stringify([scanHotspotOnly, scanGroupWithoutWiFi]));
  // 画出来的样子。动作直接叫模型（点按到动作之间隔着一小段动画）；页面上那一台的钟自己也在走、重画晚一拍，
  // 所以只等停得住的那几种样子画出来
  await load('preset=net-search-wifi');
  const scanShows = (what, pattern, acts) => soft(page.waitFor(`(() => {
    const g = document.querySelector('#ios .scan-group');
    return !!g && ${pattern}.test(g.innerText.replace(/\\s+/g, ' ').trim())
      && [...g.querySelectorAll('[data-act]')].map((e) => e.dataset.act).join(',') === ${JSON.stringify(acts)};
  })()`, { what: `首页「扫描整个网段」那一组：${what}`, timeout: 10000 }));
  await scanShows('没点过只是一个按钮「扫描整个网段」，不放解释的话', '/^扫描整个网段$/', 'scan');
  await page.eval(`(() => { live.act('scan', {}, copyOf('zh')); live.emit(); return 1; })()`);
  await scanShows('点一下就扫着：带进度的一行 +「停止扫描」', '/^正在扫描整个网段（\\d+ \\/ 253） 停止扫描$/', 'scan-stop');
  // 「停止扫描」的字在那一行里居中（和「停止投屏」一样），「扫描整个网段」照旧靠左、前面带图标
  // 量的是那几个字本身（文字节点）：量整个按钮里的内容的话，一个撑满整行的容器把靠左的字也算成「居中」
  const stopCentred = await page.eval(`JSON.stringify((() => { const b = document.querySelector('#ios .scan-group [data-act="scan-stop"]'); if (!b) return null;
    const texts = document.createTreeWalker(b, NodeFilter.SHOW_TEXT); let words = null;
    while (texts.nextNode()) if (texts.currentNode.nodeValue.trim()) { words = texts.currentNode; break; }
    if (!words) return null;
    const range = document.createRange(); range.selectNodeContents(words); const t = range.getBoundingClientRect(), r = b.getBoundingClientRect();
    return { centred: Math.abs((t.left + t.right) / 2 - (r.left + r.right) / 2) < 2, wide: r.width > 200, narrow: t.width < r.width / 2 }; })())`);
  check(stopCentred === JSON.stringify({ centred: true, wide: true, narrow: true }), '「停止扫描」的字在那一行里居中', String(stopCentred));
  await page.eval(`(() => { live.act('scan-stop', {}, copyOf('zh')); live.emit(); return 1; })()`);
  await scanShows('停了：按钮回到「扫描整个网段」', '/^扫描整个网段$/', 'scan');
  await page.eval(`(() => { const zh = copyOf('zh'); live.act('scan', {}, zh); live.advance(17000); live.emit(); return 1; })()`);
  await scanShows('扫完没找到：页脚「未扫描到车机。」，按钮照旧', '/^扫描整个网段 未扫描到车机。$/', 'scan');
  await load('preset=net-search-wifi&lang=en');
  await scanShows('英文的按钮', '/^Scan Entire Network$/', 'scan');
  // 两处「句子两边都有、用的地方不一样」的，下面那一项「Swift 的文案在原型里都有一模一样的一句」看不出来，按页面卡着：
  // 设置「画面」那一组的页脚是两句（= SettingsView）；帧率上限、分辨率上限都是就地弹出来选，不进一页；
  // 连接诊断「实时数据」那一组是两张图加三行数，页脚只在画面静止时说那一句（= LiveCastDiagnosticsView.sendingSection）
  await load('preset=settings');
  const videoFooter = await page.eval(`document.querySelector('#ios .video-setting-group .gf')?.innerText ?? null`);
  check(videoFooter === '下次投屏时生效。车机要求的帧率更低时，以车机为准。\n限制画面的最大宽度和高度：超出时按比例缩小，未超出时不放大。下次投屏时生效。仅在画面尺寸由手机决定时有效（如车机浏览器）；由车机决定时以车机为准。',
    '设置「画面」那一组的页脚：帧率上限一句、分辨率上限一句', String(videoFooter));
  // 分辨率上限和帧率上限一个样（= SettingsView.videoSection 里那两个 Picker 都是 .menu 样式）：行右边是现在的值和上下两个小箭头，
  // 点一下就地弹出 自动 / 1280 × 720 / 1920 × 1080 / 3840 × 2160（最大的一档排最后），现在的那一档打勾；选一档当场记下、菜单收起
  const resMenu = () => page.eval(`(() => {
    const r = document.querySelector('#ios .content .menu-row[data-id="res"]'), m = document.querySelector('#ios .popmenu');
    return { act: r?.dataset.act ?? null, value: r?.querySelector('.trail')?.innerText.trim() ?? null, chevron: !!r?.querySelector('.chev'), updown: !!r?.querySelector('.updown'),
      stack: live.ui.settingsStack.join('/'), setting: live.snap.settings.resolution, route: document.querySelector('#ios .content')?.dataset.route ?? null,
      menu: m ? { which: m.dataset.menu, items: [...m.querySelectorAll('.mi')].map((i) => i.innerText.trim()), checked: [...m.querySelectorAll('.mi[aria-checked="true"]')].map((i) => i.innerText.trim()) } : null };
  })()`);
  await load('preset=settings&speed=0');
  let res = await resMenu();
  check(eq([res.act, res.value, res.chevron, res.updown, res.menu, res.setting], ['open-menu', '自动', false, true, null, 'automatic']),
    '设置里的分辨率上限：默认「自动」，和帧率那一行一个样——右边是现在的值和上下两个小箭头、没有「>」，没点时不弹', JSON.stringify(res));
  await click(`#ios .content .menu-row[data-id="res"]`, '设置里的「分辨率上限」');
  res = await resMenu();
  check(eq(res.menu, { which: 'res', items: ['自动', '1280 × 720', '1920 × 1080', '3840 × 2160'], checked: ['自动'] }) && res.stack === '' && res.route === 'settings:root',
    '点「分辨率上限」：就地弹出 自动 / 1280 × 720 / 1920 × 1080 / 3840 × 2160，最大的一档排最后，现在的「自动」打勾；没有另进一页', JSON.stringify(res));
  await click(`#ios .popmenu .mi[data-id="uhd2160"]`, '菜单里的「3840 × 2160」');
  res = await resMenu();
  check(eq([res.value, res.menu, res.setting, res.stack], ['3840 × 2160', null, 'uhd2160', '']), '选了 3840 × 2160：菜单收起，那一行写「3840 × 2160」，设置里记下，人还在设置页', JSON.stringify(res));
  await click(`#ios .content .menu-row[data-id="res"]`, '再点「分辨率上限」');
  const resReopened = (await resMenu()).menu?.checked ?? null;
  await click(`#ios .menu-back`, '菜单外面');
  res = await resMenu();
  check(eq(resReopened, ['3840 × 2160']) && eq([res.value, res.menu, res.setting], ['3840 × 2160', null, 'uhd2160']), '再点开：打勾的是 3840 × 2160；点菜单外面只收起，不改', JSON.stringify([resReopened, res]));
  const videoPushes = await page.eval(`document.querySelectorAll('#ios .content .video-setting-group [data-act="push"]').length`);
  await load('preset=res-menu&speed=0&orient=landscape&lang=en');
  const resWide = await page.eval(`(() => { const ios = document.querySelector('#ios').getBoundingClientRect(), m = document.querySelector('#ios .popmenu'); if (!m) return null; const b = m.getBoundingClientRect();
    return { which: m.dataset.menu, items: [...m.querySelectorAll('.mi')].map((i) => i.innerText.trim()), inside: b.top - ios.top >= 8 && ios.bottom - b.bottom >= 8 && b.left - ios.left >= 8 && ios.right - b.right >= 8 }; })()`);
  check(videoPushes === 0 && eq(resWide, { which: 'res', items: ['Automatic', '1280 × 720', '1920 × 1080', '3840 × 2160'], inside: true }),
    '「画面」那一组没有点进一页去选的项；场景「设置 · 分辨率上限的下拉」（横放、英文）：菜单开着，整个在屏里', JSON.stringify([videoPushes, resWide]));
  await load('preset=diagnostics&speed=0');
  const sendingGroup = () => page.eval(`(() => { const g = document.querySelector('#ios .sending-group'); if (!g) return null;
    return { header: g.querySelector('.gh')?.innerText ?? null, charts: g.querySelectorAll('.chart').length, rows: [...g.querySelectorAll('.row .t')].map((e) => e.innerText), footer: g.querySelector('.gf')?.innerText ?? null }; })()`);
  check(eq(await sendingGroup(), { header: '实时数据', charts: 2, rows: ['已发送帧数', '关键帧', '重新连接'], footer: null }),
    '连接诊断「实时数据」：两张图、三行数（已发送帧数、关键帧、重新连接），平常没有页脚', JSON.stringify(await sendingGroup()));
  await page.eval(`(() => { live.world.screenStatic = true; live.advance(7000); live.emit(); return 1; })()`);
  await sleep(300);
  check((await sendingGroup())?.footer === '画面静止时发送帧率会降低，属正常现象。', '连接诊断「实时数据」：画面静止、帧率掉下来时页脚说那一句', JSON.stringify(await sendingGroup()));
  await page.eval(`(() => { live.world.screenStatic = false; live.advance(4000); live.emit(); return 1; })()`);
  await sleep(300);
  check((await sendingGroup())?.footer === null, '连接诊断「实时数据」：画面动起来之后那一句收掉', JSON.stringify(await sendingGroup()));
  // Swift 的文案在原型里都有一模一样的一句：CastCopy.swift 里不带插值的中英两句，对原型算出来的值比整句。只看原型
  // 源码里有没有这几个字的话，原型那一句多出几个字、或者这个词碰巧是别的长句的一截，都算有。原型的句子在三处：
  // 文案表，旁白用的那张小表里的停顿和「暂无」，接收端那张表里协议的叫法
  const swiftCopy = readFileSync(join(root, 'Sources/Presentation/CastCopy.swift'), 'utf8');
  const protoTables = await page.eval(`(() => {
    const leaves = (...roots) => {
      const out = [];
      const walk = (v) => { if (typeof v === 'string') out.push(v); else if (Array.isArray(v)) v.forEach(walk); else if (v && typeof v === 'object') Object.values(v).forEach(walk); };
      roots.forEach(walk);
      return out;
    };
    return { copy: leaves(copyOf('zh'), copyOf('en')), spoken: Object.values(SPOKEN).flatMap((table) => [table.pause, table.none]),
      protocols: leaves(Object.values(SINK_META).map((meta) => meta.name)) };
  })()`);
  const protoCopy = new Set(protoTables.copy);
  const protoSentences = new Set([...protoTables.copy, ...protoTables.spoken, ...protoTables.protocols]);
  // 原型里没有单独一项的几句，各是为什么。登记的句子原型里后来有了一模一样的
  // 一项、或者 Swift 里已经没有了，这一项也不过，免得名单过期
  const swiftOnly = new Map([
    ['CastLink 诊断信息', '导出的文件在分享面板里的标题；原型不模拟导出的文件'], ['CastLink Diagnostics', '同上'],
    ['网络', '网卡的叫法里兜底的词，只拼在「通过网络」那一句里；原型写在拼这一句的函数里'], ['network', '同上'],
    ['失败', '旁白念连接过程时代替叉的词，也是认不出失败原因的那一次的结果；原型不给连接过程拼旁白的句子，样例里的失败都认得出原因'],
    ['Failed', '同上'],
    ['关闭', 'CastCopy.dismiss：现在没有界面在用'], ['Close', '同上'],
    ['无', '车机浏览器详情里单独的「投屏 Wi‑Fi」那一组，存着的网络没有密码时密码那一行写的；原型没画那一组（那一行还并在「车载界面」里，只写名称）'], ['None', '同上'],
    ['未保存（手机自行连接）', '用过的车机名下没存着热点时，详情里「车机热点」那一行右边写的；原型那一行没存时只画了「未设置」一种'],
    ['Not Saved (iPhone Joins on Its Own)', '同上'],
  ]);
  const swiftSentences = new Set();
  for (const m of swiftCopy.matchAll(/pick\(\s*"((?:[^"\\]|\\.)*)"\s*,\s*"((?:[^"\\]|\\.)*)"\s*\)/g)) for (const s of [m[1], m[2]]) {
    if (!s.includes('\\(')) swiftSentences.add(s.replace(/\\(.)/g, (_, c) => ({ n: '\n', t: '\t' }[c] ?? c)));
  }
  const notInPrototype = [...swiftSentences].filter((s) => !protoSentences.has(s) && !swiftOnly.has(s));
  const staleSwiftOnly = [...swiftOnly.keys()].filter((s) => protoSentences.has(s) || !swiftSentences.has(s));
  check(swiftSentences.size > 700 && notInPrototype.length === 0 && staleSwiftOnly.length === 0,
    `Swift 的文案（不带插值的 ${swiftSentences.size} 句）在原型里都有一模一样的一句；登记的 ${swiftOnly.size} 句除外，登记的都还对`,
    [...notInPrototype.slice(0, 8).map((s) => `原型里没有「${s}」`), ...staleSwiftOnly.map((s) => `登记过期了「${s}」`)].join('；'));
  // 拿 terms 拼的句子上面那一条看不到（带着插值）：把 terms 换成 Swift 自己写的那个词，原型的文案表里（算出来的值）要有一模一样的一句。
  // MFi 证书那一组全是这样拼的；别的插值（数字、名字）的句子照旧不比
  const termsDecl = swiftCopy.slice(swiftCopy.indexOf('public var terms: Terms {'));
  const termInits = [...termsDecl.slice(0, termsDecl.indexOf('\n    }\n')).matchAll(/Terms\(([\s\S]*?)\)/g)].map((m) => m[1]);
  const swiftTerms = termInits.map((init) => Object.fromEntries([...init.matchAll(/(\w+):\s*"([^"]*)"/g)].map((m) => [m[1], m[2]])));
  const builtFromTerms = [], builtMissing = [];
  for (const m of swiftCopy.matchAll(/pick\(\s*"((?:[^"\\]|\\.)*)"\s*,\s*"((?:[^"\\]|\\.)*)"\s*\)/g)) for (const [index, raw] of [m[1], m[2]].entries()) {
    if (!/\\\(terms\.(certificate|certificateTitle|importing)\)/.test(raw)) continue;
    const plain = raw.replace(/\\\(terms\.(\w+)\)/g, (_, key) => swiftTerms[index]?.[key] ?? `\\(terms.${key})`).replace(/\\"/g, '"');
    if (plain.includes('\\(')) continue;
    builtFromTerms.push(plain);
    if (!protoCopy.has(plain)) builtMissing.push(plain);
  }
  check(swiftTerms.length === 2 && swiftTerms[0].certificate === ' MFi 证书' && swiftTerms[0].certificateTitle === 'MFi 证书' && builtFromTerms.length >= 30 && builtMissing.length === 0,
    `Swift 里拿 MFi 证书的叫法拼的句子（${builtFromTerms.length} 句），原型里都有一模一样的`, builtMissing.slice(0, 8).join('｜'));
  // 带数的句子上面两条比不到（带着插值）。等手机连上车机热点那一句的英文：原型和 Swift 是同一句，末尾「请稍候无需操作」那半句
  // 英文里也有（漏译过）
  const enWithNumbers = await page.eval(`(() => {
    const find = (o, k) => { for (const [key, v] of Object.entries(o)) { if (key === k && typeof v === 'function') return v;
      if (v && typeof v === 'object' && !Array.isArray(v)) { const f = find(v, k); if (f) return f; } } return null; };
    const E = copyOf('en');
    return { joining: find(E, 'joiningDetailUpTo')(30),
      counted: [find(E, 'stagesNormal')(1), find(E, 'stagesNormal')(4), find(E, 'sent')('1'), find(E, 'sent')('1,234')] };
  })()`);
  const swiftJoining = /"(The phone is joining the car’s hotspot, which can take up to \\\(limit\) seconds\. )"\s*\+\s*"((?:[^"\\]|\\.)*)"/.exec(swiftCopy);
  check(!!swiftJoining && enWithNumbers.joining === (swiftJoining[1] + swiftJoining[2]).replace('\\(limit)', '30') && / Please wait; no action is needed\.$/.test(enWithNumbers.joining),
    '等手机连上车机热点那一句的英文：原型和 Swift 是同一句，末尾「请稍候无需操作」那半句也在', JSON.stringify([enWithNumbers.joining, swiftJoining?.slice(1)]));
  // 英文里带数的两句分单复数（= CastCopy.diagnosticsStagesNormal / liveSent）：数是 1 时不写成 1 steps、1 frames
  check(eq(enWithNumbers.counted, ['1 step OK', '4 steps OK', '1 frame sent', '1,234 frames sent'])
    && /count == 1 \? "1 step OK" : "\\\(count\) steps OK"/.test(swiftCopy) && /frames == "1" \? "1 frame sent" : "\\\(frames\) frames sent"/.test(swiftCopy),
    '英文里「N 步正常」「已发送 N 帧」数是 1 时用单数，原型和 Swift 一样', JSON.stringify(enWithNumbers.counted));

  // ---------- 车机详情：「自动连接」开关和最下面的「删除此车机」（= CarManagementRow / CastDetailView） ----------
  // 只在用过的那一台的详情里出；自动连接跟着这台车机存、默认开；删除先问一句，确认了它名下存的一起删、退回首页
  const carPage = () => page.eval(`(() => {
    const groups = [...document.querySelectorAll('#ios .content section.group')];
    const auto = document.querySelector('#ios .content .car-auto-group'), del = document.querySelector('#ios .content .car-delete-group'), sw = auto?.querySelector('.switch'), btn = del?.querySelector('button');
    const probe = document.createElement('span'); probe.style.color = 'var(--red)'; document.querySelector('#ios .content').appendChild(probe); const red = getComputedStyle(probe).color; probe.remove();
    return { order: groups.map((g) => g.querySelector('.gh')?.innerText.trim() || g.querySelector('.row .t, .btn-row')?.innerText.trim() || ''),
      auto: auto ? { title: auto.querySelector('.t')?.innerText.trim(), on: sw?.getAttribute('aria-checked') === 'true', footer: auto.querySelector('.gf')?.innerText.trim() ?? '' } : null,
      del: del ? { title: btn?.innerText.trim(), disabled: btn?.disabled ?? null, red: btn ? getComputedStyle(btn).color === red : null, footer: del.querySelector('.gf')?.innerText.trim() ?? '', last: groups.at(-1) === del } : null,
      stack: live.ui.castStack.join('/'), dialog: live.ui.dialog?.kind ?? null };
  })()`);
  const mine = 'easyconn.reverse|HU-0001';
  await loadPreset('net-away');
  await click(`#ios .content .home-row[data-car]`, '上次用的那一台的名字那一行');
  let car = await carPage();
  check(eq(car.order, ['未在投屏', '车载界面', '自动连接', '投屏记录', '删除此车机'])
    && eq(car.auto, { title: '自动连接', on: true, footer: '此车机出现时自动开始投屏。手动停止或在车机上退出投屏后，十分钟内不自动连接；再次打开 CastLink 后恢复。' })
    && eq(car.del, { title: '删除此车机', disabled: false, red: true, footer: '', last: true }),
    '用过的那一台的详情：「车载界面」下面一行「自动连接」开关（默认开，页脚说几时自动投、停了之后几时恢复），最下面红色的「删除此车机」', JSON.stringify(car));
  await click(`#ios .content .car-auto-group .switch`, '「自动连接」开关');
  car = await carPage();
  const autoStored = await page.eval(`[live.store.carAutoConnect, live.snap.settings.reconnectsToLastReceiver ?? null]`);
  check(car.auto?.on === false && eq(autoStored, [{ [mine]: false }, null]), '拨关：记在这台车机名下（设置里没有全局的那一项）', JSON.stringify([car.auto, autoStored]));
  // 关着：它出现了不自动投，别的都不变——照样列在首页、点「开始投屏」照常投、存的东西都在
  await click(`#ios [data-act="back"]`, '返回首页');
  await page.eval(`(() => { live.world.addresses = 'wifi'; live.refreshLocalAddresses(); live.setCarOnline('headunit', true); live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  const offShown = await page.eval(`(() => { const r = document.querySelector('#ios .content .home-row'); return { casting: !!live.snap.session, title: r?.querySelector('.t')?.innerText.trim() ?? null, button: r?.closest('.group').querySelector('.home-action')?.innerText.trim() ?? null,
    wifi: live.store.wifis?.['${mine}']?.name ?? null, last: live.snap.lastReceiver?.name ?? null }; })()`);
  await click(`#ios .content .home-action`, '「开始投屏」');
  await page.eval(`(() => { live.advance(4000); live.emit(); return 1; })()`);
  await sleep(300);
  check(eq(offShown, { casting: false, title: '我的车', button: '开始投屏', wifi: 'Home-5G', last: '我的车' }) && (await page.eval(`live.snap.session?.peer?.identity ?? null`)) === 'HU-0001',
    '「自动连接」关着：这台车机出现了不自动投，照样列在首页、存的东西都在；点「开始投屏」照常投', JSON.stringify(offShown));
  // 正连着、正投着这一台：删除点不了，下面说一句；开关照旧能拨
  await click(`#ios .content .home-row`, '正在投的那一行进详情');
  car = await carPage();
  await click(`#ios .content .car-delete-group button`, '灰着的「删除此车机」（点了没反应）');
  check(eq(car.del, { title: '删除此车机', disabled: true, red: true, footer: '正在连接或投屏时无法删除。', last: true }) && car.auto?.on === false && (await carPage()).dialog === null
    && (await page.eval(`live.snap.lastReceiver?.name ?? null`)) === '我的车',
    '正在投这一台：「删除此车机」灰着，页脚「正在连接或投屏时无法删除。」，点了不弹确认框', JSON.stringify(car));
  await click(`#ios .content .car-auto-group .switch`, '把「自动连接」拨回开');
  check((await carPage()).auto?.on === true && eq(await page.eval(`live.store.carAutoConnect`), {}), '拨回开：存档里不再记这一台', JSON.stringify(await page.eval(`live.store.carAutoConnect`)));
  // 删除：先问一句——不要标题，一句正文说清后果，红色的「删除」和「取消」；取消了什么都不删
  await page.eval(`(() => { live.stopCasting(); live.advance(1000); live.store.dpi = { ...(live.store.dpi ?? {}), '${mine}': 160 }; live.emit(); return 1; })()`);
  await sleep(300);
  await click(`#ios .content .car-delete-group button`, '「删除此车机」');
  const deleteSheet = await page.eval(`(() => { const s = document.querySelector('#ios .asheet'); return s ? { message: s.querySelector('.as-msg')?.innerText.trim(), buttons: [...s.querySelectorAll('button')].map((b) => b.innerText.trim()), red: s.querySelector('.as-btn.red')?.innerText.trim() ?? null, title: !!s.querySelector('.as-title') } : null; })()`);
  await click(`#ios [data-act="dialog-cancel"]`, '「取消」');
  const afterCancel = await page.eval(`[live.snap.lastReceiver?.name ?? null, live.store.wifis?.['${mine}']?.name ?? null, live.ui.castStack.join('/')]`);
  check(eq(deleteSheet, { message: '将删除“我的车”的车机热点、屏幕 DPI 及自动连接等全部保存数据，无法恢复。搜索到此车机时，仍会出现在首页。', buttons: ['删除', '取消'], red: '删除', title: false })
    && eq(afterCancel, ['我的车', 'Home-5G', 'session']),
    '「删除此车机」先问一句：正文说清删什么、无法恢复，红色的「删除」、「取消」，没有标题；取消了什么都不删、人还在这一页', JSON.stringify([deleteSheet, afterCancel]));
  await click(`#ios .content .car-delete-group button`, '再点「删除此车机」');
  await click(`#ios [data-act="dialog-car-delete"]`, '确认框里的「删除」');
  const afterDelete = await page.eval(`(() => ({ stack: live.ui.castStack.join('/'), last: live.snap.lastReceiver, kept: ['wifis', 'dpi', 'formats', 'carAutoConnect'].filter((k) => '${mine}' in (live.store[k] ?? {})),
    remembered: !!document.querySelector('#ios .content .home-row[data-car]'), lastUsed: document.querySelector('#ios .content').innerText.includes('上次连接'), casting: !!live.snap.session }))()`);
  check(eq(afterDelete, { stack: '', last: null, kept: [], remembered: false, lastUsed: false, casting: false }),
    '确认删除：退回首页，这台车机名下存的（车机热点、屏幕 DPI、记着的像素、自动连接的开关）和「上次用的是它」都没了，首页不再把它当上次用的那一台', JSON.stringify(afterDelete));
  // 删掉之后它还在网络上：就是一台没用过的车机——列着、能点开始，详情里没有「自动连接」和「删除此车机」；下线再出现也不自动投
  await click(`#ios .content .home-row`, '删掉之后还在网络上的那一台进详情');
  car = await carPage();
  await page.eval(`(() => { live.ui.castStack = []; live.setCarOnline('headunit', false); live.advance(1000); live.setCarOnline('headunit', true); live.advance(3000); live.emit(); return 1; })()`);
  await sleep(300);
  check(car.auto === null && car.del === null && car.order.includes('车载界面') && (await page.eval(`live.snap.session == null && live.snap.receivers.rows.some((r) => r.peer.identity === 'HU-0001')`)) === true,
    '删掉之后它再出现：一台没用过的车机，详情里没有「自动连接」「删除此车机」，不自动投', JSON.stringify(car));
  // 只是搜到、从没投过的车机，车机浏览器：详情里都没有这两样
  const noManagement = {};
  for (const [preset, open] of [['dpi-car', null], ['list', `#ios .content .home-row[data-id*="192.168.43.77"]`], ['browser', `#ios .content .home-row`]]) {
    await load(`preset=${preset}&speed=0`);
    if (open) { await page.eval(`document.querySelector(${JSON.stringify(open)})?.click()`); await sleep(400); }
    const shown = await carPage();
    noManagement[preset] = [shown.auto === null, shown.del === null, shown.stack];
  }
  check(eq(noManagement, { 'dpi-car': [true, true, 'session'], list: [true, true, 'session'], browser: [true, true, 'session'] }),
    '只是搜到、没投过的车机和车机浏览器：详情里没有「自动连接」「删除此车机」', JSON.stringify(noManagement));
  // 从车机详情进「投屏记录」：推在同一个标签里，返回一层层回到这台车机的详情
  await loadPreset('net-away');
  await click(`#ios .content .home-row[data-car]`, '上次用的那一台的名字那一行');
  await click(`#ios .content [data-act="open-recent"]`, '详情里的「投屏记录」');
  const recentPushed = await page.eval(`[live.ui.tab, live.ui.castStack.join('/'), document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null]`);
  await click(`#ios [data-act="cast-open"][data-id="0"]`, '点开一次投屏');
  const castPushed = await page.eval(`[live.ui.castStack.join('/'), document.querySelector('#ios [data-act="back"]')?.innerText.trim() ?? null]`);
  await click(`#ios [data-act="back"]`, '返回投屏记录');
  await click(`#ios [data-act="back"]`, '返回车机详情');
  check(eq(recentPushed, ['cast', 'session/recent-casts', '我的车']) && eq(castPushed, ['session/recent-casts/cast-detail', '投屏记录']) && (await carPage()).stack === 'session' && (await carPage()).auto?.on === true,
    '车机详情 ›「投屏记录」› 一次投屏：都推在「投屏」这个标签里，返回写上一页的名字，一层层回到车机详情', JSON.stringify([recentPushed, castPushed]));
  await load('preset=net-away&lang=en');
  await page.eval(`document.querySelector('#ios .content .home-row[data-car]')?.click()`);
  await sleep(400);
  const carEn = await carPage();
  await page.eval(`document.querySelector('#ios .content .car-delete-group button')?.click()`);
  await sleep(300);
  const sheetEn = await page.eval(`(() => { const s = document.querySelector('#ios .asheet'); return s ? [s.querySelector('.as-msg')?.innerText.trim(), [...s.querySelectorAll('button')].map((b) => b.innerText.trim())] : null; })()`);
  check(carEn.auto?.title === 'Auto-Connect' && carEn.del?.title === 'Delete This Car'
    && eq(sheetEn, ['All saved data for “我的车”, including its hotspot, screen DPI, and auto-connect setting, will be deleted. This can’t be undone. The car still appears on the Home screen whenever it’s found.', ['Delete', 'Cancel']]),
    '英文：Auto-Connect、Delete This Car，确认框那一句和 Delete / Cancel', JSON.stringify([carEn.auto, carEn.del, sheetEn]));

  // 「自动连接」「删除此车机」说的是清单里的那一台（= carManagement(about: receiver…)）：投着投着车机从清单里走了，这一页
  // 说的还是这一次投屏，那两组不在了
  await loadPreset('streaming');
  const managedListed = await carPage();
  await page.eval(`(() => { live.setCarOnline('headunit', false); live.advance(800); live.emit(); return 1; })()`);
  await sleep(300);
  const managedGone = await carPage();
  check(managedListed.auto?.on === true && managedListed.del?.disabled === true && managedGone.auto === null && managedGone.del === null
    && (await page.eval(`live.snap.session?.phase?.kind === 'streaming' && live.snap.receivers.rows.length === 0`)) === true,
    '正在投、这一台在清单里：详情有「自动连接」和灰着的「删除此车机」；车机从清单里走了（还投着）：那两组不在了', JSON.stringify([managedListed.order, managedGone.order]));

  // 确认了却没删干净（少见）：人留在这一页，按钮下面一句红字，存着的一样没少；再点按钮那一下那一句收掉；这回删成了照旧退回首页
  await loadPreset('car-delete-failed');
  const failedDelete = await page.eval(`(() => { const g = document.querySelector('#ios .content .car-delete-group'), note = g?.querySelector('.gf .delete-failed');
    const probe = document.createElement('span'); probe.style.color = 'var(--red)'; g.appendChild(probe); const red = getComputedStyle(probe).color; probe.remove();
    return { note: note?.innerText.trim() ?? null, red: note ? getComputedStyle(note).color === red : null, stack: live.ui.castStack.join('/'), dialog: live.ui.dialog?.kind ?? null,
      kept: [live.store.lastReceiver?.name ?? null, live.store.wifis?.['${mine}']?.name ?? null], enabled: g?.querySelector('button')?.disabled === false }; })()`);
  await click(`#ios .content .car-delete-group button`, '没删成之后再点「删除此车机」');
  const retryDelete = await page.eval(`({ note: document.querySelector('#ios .content .car-delete-group .gf')?.innerText.trim() ?? null, dialog: live.ui.dialog?.kind ?? null })`);
  await page.eval(`(() => { live.world.deleteFails = false; return 1; })()`);
  await click(`#ios [data-act="dialog-car-delete"]`, '确认框里的「删除」');
  const deletedAfterRetry = await page.eval(`[live.ui.castStack.join('/'), live.store.lastReceiver, '${mine}' in (live.store.wifis ?? {})]`);
  check(eq(failedDelete, { note: '未能删除此车机，请重试。', red: true, stack: 'session', dialog: null, kept: ['我的车', 'Home-5G'], enabled: true })
    && eq(retryDelete, { note: null, dialog: 'carDelete' }) && eq(deletedAfterRetry, ['', null, false]),
    '「删除此车机」没删成：留在这一页，按钮下面一句红字，存着的一样没少；再点时那一句收掉、照旧先问；这回删成了退回首页', JSON.stringify([failedDelete, retryDelete, deletedAfterRetry]));
  // ---------- 手机的蓝牙关着 / 没允许这个 App 用蓝牙：首页在四处说出来，只说那一句、不摆「前往设置」的按钮（= carsAtHome(…bluetooth:)） ----------
  // 上次用的那一台没找到、没在办：「上次连接 · 蓝牙已关闭」；一台车机都没用过、正在找：「正在搜索车机（蓝牙已关闭）」；没找到车机
  // 没连成之后：「未找到车机（蓝牙已关闭）」；经蓝牙没要到热点：「未获取车机热点（蓝牙已关闭）」。没允许的写「未允许使用蓝牙」。
  // 去系统设置的入口：没允许时车机那一页的页顶、「设置」页最上面各一行「蓝牙　未允许使用 ›」；首页上清单空着时那一行
  // 「正在搜索车机（未允许使用蓝牙）」自己带箭头、整行可点（车机表摆着时在表下面单独一行，见车机表那一段）
  const btHome = () => page.eval(`(() => {
    const row = document.querySelector('#ios .content .home-row'), g = row?.closest('.group'), search = document.querySelector('#ios .content .search-group');
    const buttons = (x) => (x ? [...x.querySelectorAll('.btn-row')].map((b) => b.innerText.trim()) : null);
    const fits = (el) => (el ? el.scrollWidth <= el.clientWidth + 1 : null);
    return { line: row?.querySelector('.s')?.innerText.trim() ?? null, buttons: buttons(g), fits: fits(row?.querySelector('.s')), footer: g?.querySelector('.gf')?.innerText.trim() ?? null,
      searching: search?.querySelector('.row .t')?.innerText.trim() ?? null, searchButtons: buttons(search), searchFits: fits(search?.querySelector('.row .t')),
      settings: [...document.querySelectorAll('#ios .content button')].filter((b) => /前往设置|Open Settings/.test(b.innerText)).length,
      arrows: [...document.querySelectorAll('#ios .content [data-act="open-settings-bluetooth"]')].map((b) => [b.innerText.trim(), !!b.querySelector('svg')]),
      words: /蓝牙已关闭|未允许使用蓝牙|Bluetooth is off|Bluetooth not allowed/.test(document.querySelector('#ios .content').innerText) };
  })()`);
  const bt = {};
  const btPresets = ['bt-off-away', 'bt-denied-away', 'bt-off-searching', 'bt-denied-searching', 'bt-off-not-found', 'bt-denied-not-found', 'bt-off-no-hotspot', 'bt-denied-no-hotspot'];
  for (const preset of btPresets) { await loadPreset(preset); bt[preset] = await btHome(); }
  check(eq([bt['bt-off-away'].line, bt['bt-off-away'].buttons, bt['bt-off-away'].fits], ['上次连接 · 蓝牙已关闭', ['开始投屏'], true])
    && eq([bt['bt-denied-away'].line, bt['bt-denied-away'].buttons, bt['bt-denied-away'].fits], ['上次连接 · 未允许使用蓝牙', ['开始投屏'], true]),
    '上次用的那一台没找到：名字下面「上次连接 · 蓝牙已关闭」/「上次连接 · 未允许使用蓝牙」，按钮只有「开始投屏」，一行放得下', JSON.stringify([bt['bt-off-away'], bt['bt-denied-away']]));
  check(eq([bt['bt-off-searching'].searching, bt['bt-off-searching'].searchButtons, bt['bt-off-searching'].searchFits], ['正在搜索车机（蓝牙已关闭）', [], true])
    && eq([bt['bt-denied-searching'].searching, bt['bt-denied-searching'].searchButtons, bt['bt-denied-searching'].searchFits], ['正在搜索车机（未允许使用蓝牙）', [], true]),
    '一台车机都没用过、正在找：「正在搜索车机（蓝牙已关闭）」/「正在搜索车机（未允许使用蓝牙）」，下面没有按钮', JSON.stringify([bt['bt-off-searching'], bt['bt-denied-searching']]));
  check(eq([bt['bt-off-not-found'].line, bt['bt-off-not-found'].buttons, bt['bt-off-not-found'].fits], ['未找到车机（蓝牙已关闭）', ['重试'], true])
    && eq([bt['bt-denied-not-found'].line, bt['bt-denied-not-found'].buttons, bt['bt-denied-not-found'].fits], ['未找到车机（未允许使用蓝牙）', ['重试'], true]),
    '没找到车机没连成之后：「未找到车机（蓝牙已关闭）」/「未找到车机（未允许使用蓝牙）」，只有「重试」', JSON.stringify([bt['bt-off-not-found'], bt['bt-denied-not-found']]));
  // 第四处：名下没存热点时点了「开始投屏」、经蓝牙要不了。点之前说着的原因，点了之后接着说；页脚先说把蓝牙弄好再试
  const btManualAfter = '也可在手机的「设置 › 无线局域网」中连接车机热点，车机将出现在此处。';
  check(eq([bt['bt-off-no-hotspot'].line, bt['bt-off-no-hotspot'].buttons, bt['bt-off-no-hotspot'].footer, bt['bt-off-no-hotspot'].fits],
    ['未获取车机热点（蓝牙已关闭）', ['填写热点名称和密码', '重试'], '请打开手机蓝牙后重试。' + btManualAfter, true])
    && eq([bt['bt-denied-no-hotspot'].line, bt['bt-denied-no-hotspot'].buttons, bt['bt-denied-no-hotspot'].footer, bt['bt-denied-no-hotspot'].fits],
      ['未获取车机热点（未允许使用蓝牙）', ['填写热点名称和密码', '重试'], '请允许 CastLink 使用蓝牙后重试。' + btManualAfter, true]),
    '经蓝牙没要到热点、因为蓝牙用不了：「未获取车机热点（蓝牙已关闭）」/「未获取车机热点（未允许使用蓝牙）」，页脚先说把蓝牙弄好再试；「填写热点名称和密码」「重试」照旧', JSON.stringify([bt['bt-off-no-hotspot'], bt['bt-denied-no-hotspot']]));
  check(btPresets.every((p) => bt[p].settings === 0), '首页上哪一种都不摆「前往设置」字样的按钮', JSON.stringify(btPresets.map((p) => [p, bt[p].settings])));
  // 没允许、清单空着：那一行「正在搜索车机（未允许使用蓝牙）」自己带箭头、整行可点，点了去系统设置（原型里当作允许了回来）；
  // 蓝牙只是关着的那一行不带箭头、点不了
  await loadPreset('bt-denied-searching');
  await click('#ios .content .search-group [data-act="open-settings-bluetooth"]', '「正在搜索车机（未允许使用蓝牙）」那一行');
  const btAfterArrow = [await page.eval(`live.world.bt`), (await btHome()).searching, (await btHome()).arrows];
  check(eq(bt['bt-denied-searching'].arrows, [['正在搜索车机（未允许使用蓝牙）', true]]) && eq(bt['bt-off-searching'].arrows, [])
    && eq(btAfterArrow, ['allowed', '正在搜索车机', []]),
    '没允许用蓝牙、清单空着：「正在搜索车机（未允许使用蓝牙）」那一行带箭头，点了去系统设置；关着的那一种不带。允许了回来那半句和箭头都撤掉',
    JSON.stringify([bt['bt-denied-searching'].arrows, bt['bt-off-searching'].arrows, btAfterArrow]));
  // 蓝牙这时又能用了：第四处那一句回到平常的「未能通过蓝牙获取车机热点」和平常的页脚
  await loadPreset('bt-off-no-hotspot');
  await page.eval(`(() => { live.world.bt = 'allowed'; live.emit(); return 1; })()`);
  await sleep(250);
  const btUsableAgain = await btHome();
  check(btUsableAgain.line === '未能通过蓝牙获取车机热点' && btUsableAgain.words === false && eq(btUsableAgain.buttons, ['填写热点名称和密码', '重试']),
    '经蓝牙没要到热点之后蓝牙又能用了：那一句回到「未能通过蓝牙获取车机热点」，不再带蓝牙关着的原因', JSON.stringify(btUsableAgain));
  // 入口：没允许时车机那一页的页顶、「设置」页最上面各一行「蓝牙　未允许使用 ›」（= bluetoothPermissionRow）
  const btPermissionRow = () => page.eval(`(() => {
    const r = document.querySelector('#ios .content .bluetooth-permission'), groups = [...document.querySelectorAll('#ios .content section.group')];
    return r ? { title: r.querySelector('.t')?.innerText.trim() ?? null, value: r.querySelector('.trail')?.innerText.trim() ?? null, chevron: !!r.querySelector('svg.chev'),
      first: groups[0] === r.closest('section.group'), tappable: r.tagName === 'BUTTON' && r.dataset.act === 'open-settings-bluetooth' } : null;
  })()`);
  const btPermissionEntry = { title: '蓝牙', value: '未允许使用', chevron: true, first: true, tappable: true };
  await loadPreset('bt-denied-car-page');
  const btOnCarPage = await btPermissionRow();
  await loadPreset('bt-denied-settings');
  const btOnSettings = await btPermissionRow();
  await loadPreset('bt-denied-away');
  await click('#ios .content .home-row', '首页那一组的名字那一行（箭头）');
  const btFromHome = await btPermissionRow();
  await loadPreset('bt-denied-not-found');
  await click('#ios .content .home-row', '「未找到车机」那一组的名字那一行');
  const btFromNotFound = await btPermissionRow();
  check(eq(btOnCarPage, btPermissionEntry) && eq(btOnSettings, btPermissionEntry) && eq(btFromHome, btPermissionEntry) && eq(btFromNotFound, btPermissionEntry),
    '没允许用蓝牙：车机那一页的页顶（从首页那一组的箭头点进去就看到；没成的那一次的详情也一样）、「设置」页最上面各一行「蓝牙　未允许使用 ›」', JSON.stringify([btOnCarPage, btOnSettings, btFromHome, btFromNotFound]));
  // 点了：原型里当作去系统设置里允许了、回来——那一行没了，首页那一句撤掉
  await click('#ios .content .bluetooth-permission', '「蓝牙　未允许使用 ›」');
  const btAfterAllow = [await btPermissionRow(), await page.eval(`live.world.bt`)];
  await page.eval(`(() => { live.act('back', {}, copyOf('zh')); live.emit(); return 1; })()`);
  await sleep(300);
  const btHomeAfterAllow = await btHome();
  check(eq(btAfterAllow, [null, 'allowed']) && btHomeAfterAllow.line === '未找到车机' && btHomeAfterAllow.words === false,
    '去系统设置里允许了回来：那一行没了，首页那一句回到「未找到车机」', JSON.stringify([btAfterAllow, btHomeAfterAllow]));
  // 不给这一行的时候：蓝牙关着（系统开关，App 跳不过去）、还没问过、能用；选的协议用不着蓝牙
  const btNoEntry = {};
  for (const state of ['off', 'unknown', 'allowed']) for (const preset of ['bt-denied-car-page', 'bt-denied-settings']) {
    await loadPreset(preset);
    await page.eval(`(() => { live.world.bt = '${state}'; live.emit(); return 1; })()`);
    await sleep(200);
    btNoEntry[`${state}/${preset}`] = await btPermissionRow();
  }
  await loadPreset('bt-denied-settings');
  await page.eval(`(() => { live.act('protocol', { id: 'carlife' }, copyOf('zh')); live.world.bt = 'denied'; live.ui.tab = 'settings'; live.ui.settingsStack = []; live.emit(); return 1; })()`);
  await sleep(250);
  btNoEntry.carlife = await btPermissionRow();
  check(Object.values(btNoEntry).every((x) => x === null), '那一行不给的时候：蓝牙关着、还没问过许可、蓝牙能用；选的协议用不着蓝牙', JSON.stringify(btNoEntry));
  // 不说的时候：能用、还没问过许可；手机已经在车机的网络上；正在连；清单里已经有车机；正在投；选的协议用不着蓝牙
  const quiet = {};
  const withBluetooth = async (name, hash, state, then = null) => {
    await load(hash);
    await page.eval(`(() => { live.world.bt = '${state}'; ${then ?? ''} live.emit(); return 1; })()`);
    await sleep(300);
    const seen = await btHome();
    quiet[name] = [seen.line ?? seen.searching, seen.settings, seen.words];
  };
  await withBluetooth('能用', 'preset=net-away&speed=0', 'allowed');
  await withBluetooth('还没问过', 'preset=net-away&speed=0', 'unknown');
  await withBluetooth('在车机的网络上', 'preset=net-no-car&speed=0', 'denied');
  await withBluetooth('正在连', 'preset=net-away&speed=0', 'denied', `live.act('join-cast', { id: 'easyconn.reverse|HU-0001' }, copyOf('zh')); live.advance(1500);`);
  await withBluetooth('清单里有车机', 'preset=list&speed=0', 'denied');
  await withBluetooth('正在投', 'preset=home-casting&speed=0', 'off');
  await withBluetooth('车机浏览器', 'preset=browser&speed=0', 'denied');
  // 选的是另一种找车机的协议（自己广播着找）：蓝牙关着碍不着它找车机，「正在搜索车机」不带那一句
  await withBluetooth('另一种车机协议', 'preset=bt-off-searching&speed=0', 'off', `live.act('protocol', { id: 'carlife' }, copyOf('zh')); live.world.bt = 'off'; live.ui.tab = 'cast'; live.advance(800);`);
  check(eq(quiet['能用'], ['上次连接', 0, false]) && eq(quiet['还没问过'], ['上次连接', 0, false]) && eq(quiet['在车机的网络上'], ['已连接车机热点，未发现车机', 0, false])
    && /^正在连接车机热点/.test(quiet['正在连'][0] ?? '') && eq(quiet['正在连'].slice(1), [0, false])
    && ['清单里有车机', '正在投', '车机浏览器', '另一种车机协议'].every((k) => eq(quiet[k].slice(1), [0, false])),
    '蓝牙那一句不说的时候：能用、还没问过许可、手机已经在车机的网络上、正在连、清单里已经有车机、正在投、选的协议用不着蓝牙', JSON.stringify(quiet));
  await load('preset=bt-denied-not-found&lang=en');
  const btEn = [(await btHome()).line, (await btHome()).buttons];
  await load('preset=bt-off-away&lang=en');
  btEn.push((await btHome()).line);
  await load('preset=bt-denied-searching&lang=en');
  btEn.push((await btHome()).searching, (await btHome()).searchButtons);
  await load('preset=bt-off-no-hotspot&lang=en');
  btEn.push((await btHome()).line, (await btHome()).footer);
  await load('preset=bt-denied-settings&lang=en');
  const btEntryEn = await btPermissionRow();
  check(eq(btEn, ['The car wasn’t found (Bluetooth not allowed)', ['Try Again'], 'Last connected · Bluetooth is off', 'Searching for cars (Bluetooth not allowed)', [],
    'Couldn’t get its hotspot (Bluetooth is off)', 'Turn on the phone’s Bluetooth, then try again. Or join the car’s hotspot in the phone’s Settings › Wi‑Fi; the car then shows up here.'])
    && eq([btEntryEn?.title, btEntryEn?.value], ['Bluetooth', 'Not Allowed']),
    '英文：两件事并排用「 · 」，接原因用半角括号、前面空一格；第四处和页脚；那一行 Bluetooth / Not Allowed', JSON.stringify([btEn, btEntryEn]));
  // 蓝牙一关 / 没允许，先前在蓝牙里听到的车机当场作废：「蓝牙听到车机」那一组收掉，首页回到「正在搜索车机（蓝牙已关闭）」；
  // 之后点上次用的那一台（存着热点、车机不在跟前），等满说的是「未找到车机（蓝牙已关闭）」——不当车机还在旁边
  await load('preset=ble-nearby&speed=0');
  const btHeardBefore = [(await bText()).includes('蓝牙已发现'), await page.eval(`live.world.bleCar`)];
  await page.eval(`(() => { live.world.bt = 'off'; live.emit(); return 1; })()`);
  await sleep(250);
  const btHeardAfter = [(await bText()).includes('蓝牙已发现'), (await btHome()).searching];
  await load('preset=net-away&speed=0');
  const btStaleHeard = await page.eval(`(() => { const w = live.world; w.bleCar = 'headunit'; w.carNowhere = true; w.bt = 'off';
    live.act('join-cast', { id: 'easyconn.reverse|HU-0001' }, copyOf('zh')); live.advance(BLE_JOIN_LIMIT_MS + 1000); live.emit();
    return [live.ui.joinFailed?.why ?? null, live.snap.session?.phase?.kind ?? null]; })()`);
  await sleep(250);
  check(eq(btHeardBefore, [true, 'headunit']) && eq(btHeardAfter, [false, '正在搜索车机（蓝牙已关闭）']) && eq(btStaleHeard, ['carNotFound', null]) && (await btHome()).line === '未找到车机（蓝牙已关闭）',
    '蓝牙一关，先前听到的车机作废：那一组收掉、回到「正在搜索车机（蓝牙已关闭）」；之后点上次用的那一台等满，说「未找到车机（蓝牙已关闭）」', JSON.stringify([btHeardBefore, btHeardAfter, btStaleHeard]));
  // 「填写热点名称和密码」只在这台车机名下没存着热点时给（= carsAtHome 里的 withoutTheHotspotForm）：蓝牙没要到、名下没存——
  // 先「填写热点名称和密码」再「重试」；之后在它的详情里填了热点——那一组只剩「重试」，那一句和页脚不变。「存着」带着密码才算
  // （= countsAsOnRecord）：只存了名称的照「没存」办，按钮照给
  await loadPreset('net-away-ble-failed');
  const fillBefore = await netGroup();
  await page.eval(`(() => { live.store.wifis = { ...(live.store.wifis ?? {}), 'easyconn.reverse|HU-0001': { name: 'Car-AP', password: '' } }; live.emit(); return 1; })()`);
  await sleep(300);
  const btFillNameOnly = await netGroup();
  await page.eval(`(() => { live.store.wifis = { ...(live.store.wifis ?? {}), 'easyconn.reverse|HU-0001': { name: 'Car-AP', password: 'car-pass-1234' } }; live.emit(); return 1; })()`);
  await sleep(300);
  const fillAfter = await netGroup();
  check(eq(fillBefore.buttons, ['填写热点名称和密码', '重试']) && eq(btFillNameOnly.buttons, ['填写热点名称和密码', '重试']) && eq(fillAfter.buttons, ['重试'])
    && eq([fillAfter.text, fillAfter.footer, fillAfter.car], [fillBefore.text, fillBefore.footer, fillBefore.car]) && fillBefore.text === '未能通过蓝牙获取车机热点',
    '「填写热点名称和密码」只在这台车机名下没存着热点时给：存着之后那一组只剩「重试」，那一句、页脚、点进哪里都不变；只存了名称的不算存着', JSON.stringify([fillBefore, btFillNameOnly, fillAfter]));

  // ---------- 第一次打开的引导：第 2、3 页。正路是蓝牙（App 经蓝牙发现车机、向它取热点、自己连上） ----------
  // 字和 Swift 的逐句一样：CastCopy.onboardingPages 是直接写的字符串、不走 pick，下面「Swift 的文案在原型里都有」那一条看不到它
  const onbSwift = (() => {
    const source = readFileSync(join(root, 'Sources/Presentation/CastCopy.swift'), 'utf8');
    const pages = source.slice(source.indexOf('public var onboardingPages'), source.indexOf('public var onboardingNext'));
    const english = pages.indexOf('return [', pages.indexOf('return [') + 1);
    // 句子里插着的词（\\(terms.tap)、\\(startCasting)）换成 Swift 自己写的那个：中文取第一个、英文取第二个
    const tap = /Terms\(\s*tap: "([^"]*)"[\s\S]*?Terms\(\s*tap: "([^"]*)"/.exec(source);
    const picked = (name) => new RegExp(`public var ${name}: String \\{ pick\\("([^"]*)", "([^"]*)"\\) \\}`).exec(source);
    const strings = (text, which) => [...text.matchAll(/"((?:[^"\\]|\\.)*)"/g)].map((m) => m[1]
      .replace(/\\\(terms\.tap\)/g, () => tap?.[which] ?? '?').replace(/\\\((\w+)\)/g, (_, name) => picked(name)?.[which] ?? '?').replace(/\\(.)/g, '$1'));
    return { zh: strings(pages.slice(0, english), 1), en: strings(pages.slice(english), 2) };
  })();
  const onbProto = await page.eval(`(() => { const flat = (lang) => copyOf(lang).onboarding.flatMap((p) => [p.title, p.body, ...(p.options ?? []), ...(p.note ? [p.note] : [])]);
    return { zh: flat('zh'), en: flat('en'), titles: copyOf('zh').onboarding.map((p) => p.title) }; })()`);
  check(onbSwift.zh.length === 10 && onbSwift.en.length === 10 && eq(onbSwift.zh, onbProto.zh) && eq(onbSwift.en, onbProto.en),
    '引导三页的字（标题、正文、三步、小字）和 Swift 的逐句一样，中英各 10 句', JSON.stringify([onbSwift, onbProto]));
  // App 里竖放时标题是 34 点的大标题，常见的屏一行放 10 个字，多了会折出一个字的尾巴
  check(onbProto.titles.every((t) => [...t].length <= 10), '引导的中文标题都不超过 10 个字', JSON.stringify(onbProto.titles));
  const onbPage = () => page.eval(`(() => { const o = document.querySelector('#ios .onb'); if (!o) return null;
    const opts = o.querySelector('.opts'), note = o.querySelector('.note'), text = o.querySelector('.text > p:not(.note)'), h1 = o.querySelector('h1'), step = o.querySelector('.opts .row .t');
    const px = (el, prop) => parseFloat(getComputedStyle(el)[prop]);
    return { title: h1?.innerText ?? null, body: text?.innerText ?? null, steps: [...o.querySelectorAll('.opts .row .t')].map((e) => e.innerText.trim()),
      glyphs: [...o.querySelectorAll('.opts .row')].map((r) => r.querySelector('.glyph svg')?.innerHTML ?? null), note: note?.innerText ?? null,
      noteBelowSteps: opts && note ? Math.round(note.getBoundingClientRect().top) >= Math.round(opts.getBoundingClientRect().bottom) : null,
      noteSmaller: note && step ? px(note, 'fontSize') < px(step, 'fontSize') : null, noteAlign: note ? getComputedStyle(note).textAlign : null,
      noteQuiet: note && text ? getComputedStyle(note).color === getComputedStyle(text).color : null,
      titleLines: h1 ? Math.round(h1.getBoundingClientRect().height / px(h1, 'lineHeight')) : null,
      skip: !!o.querySelector('button.skip'), cta: o.querySelector('.cta')?.innerText ?? null }; })()`);
  await loadPreset('onboarding-network');
  const onb2 = await onbPage();
  check(!!onb2 && eq([onb2.title, onb2.body, onb2.steps, onb2.note], ['连接车机', 'CastLink 通过蓝牙发现车机，并自动连接车机热点。首次使用时：',
    ['在车机上打开投屏应用', '打开手机蓝牙，靠近车机', '车机出现后，轻点「开始投屏」'], '无法使用蓝牙时，也可在手机的「设置 › 无线局域网」中连接车机热点。'])
    && onb2.titleLines === 1 && onb2.skip === true && onb2.cta === '继续',
    '引导第 2 页：标题「连接车机」，正文说蓝牙发现、自动连热点，三步是车机上打开投屏应用 / 手机开蓝牙靠近 / 车机出现后点「开始投屏」', JSON.stringify({ ...onb2, glyphs: undefined }));
  check(!!onb2 && onb2.glyphs.length === 3 && onb2.glyphs.every((g) => !!g) && new Set(onb2.glyphs).size === 3
    && eq(onb2.glyphs, await page.eval(`[ICON.car(), ICON.phoneWaves(), ICON.airplay()].map((html) => { const d = document.createElement('div'); d.innerHTML = html; return d.querySelector('svg').innerHTML; })`)),
    '引导第 2 页：三步前面的图标依次是车、手机带电波、投屏', JSON.stringify(onb2?.glyphs.map((g) => g?.slice(0, 40))));
  check(!!onb2 && onb2.noteBelowSteps === true && onb2.noteSmaller === true && onb2.noteAlign === 'left' && onb2.noteQuiet === true,
    '引导第 2 页：手动连热点那一条只是三步下面的一行小字（小一号、次要色、靠左）', JSON.stringify(onb2));
  check(!!onb2 && ![onb2.body, ...onb2.steps].some((t) => /无线局域网|打开热点/.test(t ?? '')), '引导第 2 页：正文和三步里不叫人去系统设置里连热点、不叫人在车机上开热点', JSON.stringify(onb2?.steps));
  // 配对不是必经的一步（多数时候连上就通，没有等人点「配对」的那一段）：引导里不提；车机真要求时首页那一组当场会说
  check(onbProto.zh.slice(2, 8).every((t) => !t.includes('配对')) && onbProto.en.slice(2, 8).every((t) => !/pair/i.test(t)), '引导第 2 页：不把「配对」写成一步', JSON.stringify([onbProto.zh.slice(2, 8), onbProto.en.slice(2, 8)]));
  await loadPreset('onboarding-permission');
  const onb3 = await onbPage();
  check(!!onb3 && eq([onb3.title, onb3.body, onb3.steps, onb3.note], ['允许本地网络和蓝牙', 'CastLink 通过蓝牙发现车机，通过本地网络传输画面。系统将分别请求授权，请允许。', [], null])
    && onb3.titleLines === 1 && onb3.skip === false && onb3.cta === '开始搜索',
    '引导第 3 页：标题「允许本地网络和蓝牙」，正文说两样各做什么、系统会分别问；不能跳过', JSON.stringify({ ...onb3, glyphs: undefined }));
  // 点「开始搜索」：先是本地网络的许可，答了紧接着是蓝牙的，都答了才是首页（第 3 页说的「分别请求授权」）
  const alertTitle = () => page.eval(`document.querySelector('#ios .alert b')?.innerText ?? null`);
  await click('#ios .onb .cta', '「开始搜索」');
  const promptOne = await alertTitle();
  await click('#ios [data-act="ln-allow"]', '本地网络的许可：「好」');
  const promptTwo = await alertTitle();
  const between = await page.eval(`[live.ui.onboarding, live.store.onboarded, live.world.bt]`);
  await click('#ios [data-act="bt-allow"]', '蓝牙的许可：「好」');
  check(promptOne === '“CastLink”想要查找并连接到本地网络上的设备' && promptTwo === '“CastLink”想要使用蓝牙' && eq(between, [null, true, 'unknown'])
    && (await alertTitle()) === null && (await page.eval(`live.world.bt`)) === 'allowed' && (await page.eval(`!!document.querySelector('#ios .onb')`)) === false,
    '引导走完：先问本地网络、紧接着问蓝牙，都答了回到首页', JSON.stringify([promptOne, promptTwo, between]));
  await load('preset=onboarding-network&lang=en');
  const onb2en = await onbPage();
  await load('preset=onboarding-permission&lang=en');
  const onb3en = await onbPage();
  check(!!onb2en && !!onb3en && eq([onb2en.title, onb2en.body, onb2en.steps, onb2en.note, onb3en.title, onb3en.body], ['Connect to Your Car',
    'CastLink finds your car over Bluetooth and joins its hotspot automatically. The first time:',
    ['Open the projection app on the car', 'Turn on Bluetooth on your iPhone and stay near the car', 'When the car appears, tap Start Casting'],
    'If Bluetooth can’t be used, you can also join the car’s hotspot in Settings › Wi‑Fi on your iPhone.', 'Allow Local Network and Bluetooth',
    'CastLink uses Bluetooth to find your car and the local network to send video. iOS asks for each permission separately; allow both.']),
    '引导第 2、3 页的英文', JSON.stringify([onb2en, onb3en].map((x) => ({ ...x, glyphs: undefined }))));
  // 横放：字比那一格高时在格里滚，不压到「继续」那一排上
  await load('preset=onboarding-network&lang=en&orient=landscape');
  const onbLandscape = await page.eval(`(() => { const t = document.querySelector('#ios .onb .text'), b = document.querySelector('#ios .onb .bottom'); if (!t || !b) return null;
    return { textBottom: Math.round(t.getBoundingClientRect().bottom), bottomTop: Math.round(b.getBoundingClientRect().top), scrolls: t.scrollHeight > t.clientHeight }; })()`);
  check(!!onbLandscape && onbLandscape.textBottom <= onbLandscape.bottomTop, '引导第 2 页横放（英文）：字那一格不压到「继续」那一排上，放不下的在格里滚', JSON.stringify(onbLandscape));
  await load('preset=list&speed=0');

  // ---------- 首页那张车机表（App 已照它写；预设 carlist-*、add-car-*） ----------
  // 记着的车机和这一轮搜到的排成一张表：搜到的在上、图示右下角一个绿点，名字后面紧跟着画怎么搜到的；没搜到的图示是灰的。
  // 这几个预设里蓝牙里听到的车机认不出是哪一台（世界里那个开关关着）：上次用的那一台没在网络上发现时算在它名下
  const tableFrozen = async (preset, more = '') => {
    await load(`preset=${preset}&speed=0${more}`);
    await page.waitFor(`typeof live !== 'undefined' && live.preset === ${JSON.stringify(preset)}`, { what: preset });
    await sleep(300);
  };
  const carTable = async () => JSON.parse(await page.eval(`JSON.stringify([...document.querySelectorAll('#ios-main .content section.group')].filter((g) => g.querySelector('.home-row')).map((g) => {
    const row = g.querySelector('.home-row'), tile = row.querySelector('.car-tile');
    return { name: row.querySelector('.t .nm')?.innerText.trim() ?? row.querySelector('.t')?.innerText.trim(), sub: row.querySelector('.s')?.innerText.trim(),
      dot: !!row.querySelector('.online-dot'), grey: !!tile && tile.getAttribute('style').includes('--gray'),
      links: [...row.querySelectorAll('.found-by i')].map((i) => i.dataset.link + (i.classList.contains('lit') ? '*' : '')),
      buttons: [...g.querySelectorAll('button.btn-row')].map((b) => b.innerText.trim() + (b.disabled ? '（灰）' : '')),
      opens: row.tagName === 'BUTTON', label: row.getAttribute('aria-label'), footer: g.querySelector('.gf')?.innerText.trim() ?? '' };
  }))`));
  const column = (rows, key) => rows.map((x) => x[key]);
  const tableHint = '请在车机上打开投屏应用，并让手机靠近车机。';
  await tableFrozen('carlist');
  let table = await carTable();
  check(eq(column(table, 'name'), ['我的车', '越野车', '旅行车', '皮卡']) && eq(column(table, 'sub'), ['上次连接', '未在投屏', '未发现', '未发现'])
    && eq(column(table, 'dot'), [true, true, false, false]) && eq(column(table, 'grey'), [false, false, true, true])
    && eq(column(table, 'links'), [['wifi'], ['wifi'], [], []]) && eq(column(table, 'buttons'), [['开始投屏'], ['开始投屏'], ['开始投屏'], ['开始投屏']])
    && column(table, 'opens').every((x) => x === true) && eq(column(table, 'footer'), ['', '', '', tableHint]),
    '车机表：搜到的两台在上（绿点、Wi‑Fi 图标），没搜到的两台在下（灰的图示、「未发现」）；每一台都有「开始投屏」、都点得进去；怎么办的那一句只在最后一行下面说一遍', JSON.stringify(table));
  check(eq(column(table, 'label'), ['我的车，Wi‑Fi 已发现，上次连接', '越野车，Wi‑Fi 已发现，未在投屏', '旅行车，未发现', '皮卡，未发现']),
    '车机表：旁白把怎么搜到的并进那一行的一整句', JSON.stringify(column(table, 'label')));
  // 小图标紧跟在名字后面（不在那一行最右边，最右边只有箭头）；样子是一个正方形的色块、图形在中间镂空、外面没有框
  const iconLook = JSON.parse(await page.eval(`JSON.stringify((() => {
    const row = document.querySelector('#ios-main .content .home-row'), name = row.querySelector('.nm').getBoundingClientRect();
    const icon = row.querySelector('.found-by i'), box = icon.getBoundingClientRect(), svg = icon.querySelector('svg'), css = getComputedStyle(icon);
    const chevron = [...row.querySelectorAll('svg')].at(-1).getBoundingClientRect();
    return { gap: Math.round(box.left - name.right), square: Math.abs(box.width - box.height) <= 1, toChevron: Math.round(chevron.left - box.right),
      cutOut: !!svg.querySelector('mask') && svg.querySelector('rect[mask]')?.getAttribute('fill') === 'currentColor',
      frame: css.borderTopWidth !== '0px' || css.backgroundColor !== 'rgba(0, 0, 0, 0)' || css.boxShadow !== 'none' };
  })())`));
  check(iconLook.gap >= 0 && iconLook.gap <= 12 && iconLook.toChevron > 40 && iconLook.square && iconLook.cutOut && iconLook.frame === false,
    '车机表：小图标紧跟在名字后面（离最右边的箭头还远），是一个正方形的色块、图形镂空、外面没有框', JSON.stringify(iconLook));
  check((await page.eval(`[...document.querySelectorAll('#ios-main .content .group')].some((g) => g.innerText.includes('正在搜索车机'))`)) === false,
    '车机表：表里有行的时候不另画「正在搜索车机」那一组');
  // 记着的每一台都进得去车机页：没搜到、又不是上次用的那一台也一样
  await click(`#ios .content .home-row[data-car="easyconn.reverse|HU-0003"]`, '旅行车的名字那一行');
  const wagonPage = JSON.parse(await page.eval(`JSON.stringify({ title: document.querySelector('#ios .nav-title')?.innerText.trim() ?? null, head: document.querySelector('#ios .detail-head .t')?.innerText.trim() ?? null,
    start: !!document.querySelector('#ios .content [data-act="cast-pick"], #ios .content [data-act="join-cast"]'), auto: !!document.querySelector('#ios .content .car-auto-row'),
    remove: document.querySelector('#ios .content [data-act="delete-car"]')?.innerText.trim() ?? null, net: document.querySelector('#ios .content .net-row .trail')?.innerText.trim() ?? null })`));
  check(eq(wagonPage, { title: '旅行车', head: '未在投屏', start: false, auto: true, remove: '删除此车机', net: '未连接车机热点' }),
    '车机表：没搜到的另一台也进得了车机页——顶上「未在投屏」、没有按钮，有「自动连接」和「删除此车机」', JSON.stringify(wagonPage));
  // 在它的车机页里删掉：它那一行当场没了，那一句挪到剩下的最后一行「未发现」下面
  await click(`#ios .content [data-act="delete-car"]`, '「删除此车机」');
  await click(`#ios [data-act="dialog-car-delete"]`, '确认框里的「删除此车机」');
  table = await carTable();
  check(eq(column(table, 'name'), ['我的车', '越野车', '皮卡']) && eq(column(table, 'footer'), ['', '', tableHint]), '车机表：删掉一台没搜到的，它那一行没了，别的不动', JSON.stringify(table));
  await tableFrozen('carlist', '&lang=en');
  table = await carTable();
  check(eq(column(table, 'sub'), ['Last connected', 'Not casting', 'Not found', 'Not found']) && table[3].footer === 'Open the projection app on the car and keep the phone near the car.'
    && table[0].label === '我的车, Found on Wi‑Fi, Last connected', '车机表的英文（车机的名字是它自己报的，不译）', JSON.stringify(table));
  // 刚打开、还没找满一轮：不下「未发现」的结论，下面也不说话；找满了原地换字，行不挪
  await tableFrozen('carlist-searching');
  table = await carTable();
  const early = [column(table, 'name'), column(table, 'sub'), column(table, 'footer')];
  await page.eval(`(() => { live.advance(20000); live.emit(); return 1; })()`);
  await painted();
  table = await carTable();
  check(eq(early, [['我的车', '越野车', '旅行车', '皮卡'], ['上次连接', '未在投屏', '未在投屏', '未在投屏'], ['', '', '', '']])
    && eq([column(table, 'name'), column(table, 'sub'), column(table, 'footer')], [['我的车', '越野车', '旅行车', '皮卡'], ['上次连接', '未在投屏', '未发现', '未发现'], ['', '', '', tableHint]]),
    '车机表：还没找满一轮时没搜到的只写是谁；找满了原地换成「未发现」、下面说怎么办，行不挪', JSON.stringify([early, table]));
  // 只有一台车的几种时候
  await tableFrozen('carlist-one-away');
  table = await carTable();
  check(table.length === 1 && eq([table[0].sub, table[0].dot, table[0].grey, table[0].links, table[0].buttons, table[0].opens, table[0].footer, table[0].label],
    ['上次连接 · 未发现', false, true, [], ['开始投屏'], true, tableHint, '我的车，上次连接，未发现']),
    '车机表 · 一台 · 没搜到：「上次连接 · 未发现」，灰的图示，按钮还是「开始投屏」，下面一句怎么办', JSON.stringify(table));
  await tableFrozen('carlist-one-on-net');
  table = await carTable();
  check(table.length === 1 && eq([table[0].sub, table[0].dot, table[0].buttons, table[0].footer], ['已连接车机热点，未发现车机', false, ['开始投屏'], '请在车机上打开投屏应用。']),
    '车机表 · 一台 · 手机连着它的热点、投屏应用没开：照原来那一句，按钮照样点得了，下面只有请在车机上打开投屏应用', JSON.stringify(table));
  // 点了：直接在这张网上去连它，连上了接着投
  await click(`#ios .content [data-act="join-cast"]`, '手机连着它的热点时的「开始投屏」');
  await page.eval(`(() => { live.advance(12000); live.emit(); return 1; })()`);
  await painted();
  const onNetCast = (await carTable())[0];
  check(!!onNetCast && onNetCast.sub.startsWith('正在投屏') && eq(onNetCast.buttons, ['停止投屏']), '车机表：手机连着它的热点、车机没报到时点「开始投屏」，直接去连它、投起来', JSON.stringify(onNetCast));
  await tableFrozen('carlist-bt-off');
  table = await carTable();
  check(eq(column(table, 'sub'), ['上次连接 · 蓝牙已关闭', '未发现', '未发现']) && column(table, 'footer').every((x) => x === '') && column(table, 'buttons').every((x) => eq(x, ['开始投屏'])),
    '车机表 · 蓝牙关着：上次用的那一台说蓝牙已关闭，别的行不带括号；下面不添怎么连的话', JSON.stringify(table));
  // 没允许这个 App 用蓝牙：表里各行不带那半句，表下面单独一行「未允许使用蓝牙」带箭头，点了去系统设置；没有「前往设置」字样的按钮
  await tableFrozen('carlist-bt-denied');
  table = await carTable();
  const deniedLine = () => page.eval(`JSON.stringify([...document.querySelectorAll('#ios .content [data-act="open-settings-bluetooth"]')].map((b) => [b.innerText.trim(), !!b.querySelector('svg')]))`);
  const lineBefore = JSON.parse(await deniedLine());
  await click('#ios .content .bluetooth-line-group [data-act="open-settings-bluetooth"]', '表下面「未允许使用蓝牙」那一行');
  const lineAfter = [JSON.parse(await deniedLine()), await page.eval(`live.world.bt`)];
  check(eq(column(table, 'sub'), ['上次连接 · 未发现', '未发现', '未发现']) && eq(lineBefore, [['未允许使用蓝牙', true]]) && eq(lineAfter, [[], 'allowed'])
    && (await page.eval(`[...document.querySelectorAll('#ios .content button')].every((b) => !/前往设置/.test(b.innerText))`)) === true,
    '车机表 · 没允许用蓝牙：各行不带那半句；表下面单独一行「未允许使用蓝牙」带箭头，点了去系统设置（允许了那一行撤掉）', JSON.stringify([table, lineBefore, lineAfter]));
  // 只在蓝牙里搜到：算在上次用的那一台名下——它那一行自己说，不另摆一组；点了那一行原地换字，正在用的那一路点亮
  await tableFrozen('carlist-one-bt');
  table = await carTable();
  check(table.length === 1 && eq([table[0].name, table[0].sub, table[0].dot, table[0].links, table[0].buttons, table[0].opens, table[0].footer, table[0].label],
    ['我的车', '蓝牙已发现', true, ['bluetooth'], ['开始投屏'], true, '', '我的车，蓝牙已发现']),
    '车机表 · 只在蓝牙里搜到：绿点、蓝牙图标、「蓝牙已发现」，只有这一组；旁白不把「蓝牙已发现」说两遍', JSON.stringify(table));
  await click(`#ios .content [data-act="join-cast"]`, '只在蓝牙里搜到的那一台的「开始投屏」');
  await page.eval(`(() => { live.advance(1500); live.emit(); return 1; })()`);
  await painted();
  const asking = (await carTable())[0];
  await page.eval(`(() => { live.advance(2000); live.emit(); return 1; })()`);
  await painted();
  const joining = (await carTable())[0];
  await page.eval(`(() => { live.advance(12000); live.emit(); return 1; })()`);
  await painted();
  const casting = (await carTable())[0];
  check(eq([asking.sub, asking.links, asking.buttons, asking.opens], ['正在获取车机热点', ['bluetooth*'], ['停止投屏'], false])
    && /^正在连接车机热点（\d+ \/ 30 秒）$/.test(joining.sub) && eq([joining.links, joining.buttons], [['wifi*'], ['停止投屏']])
    && casting.sub.startsWith('正在投屏') && eq([casting.links, casting.buttons], [['wifi*'], ['停止投屏']]),
    '车机表：点了之后那一行原地换字——经蓝牙要热点时蓝牙图标点亮，连它的热点、投着时 Wi‑Fi 图标点亮', JSON.stringify([asking, joining, casting]));
  // 一次只办一台：一台正带着热点去连 / 正经蓝牙要热点 / 正投着，别的车机留在表里、按钮是灰的，那一句不下「未发现」的结论
  await tableFrozen('carlist-joining');
  table = await carTable();
  check(eq(column(table, 'name'), ['我的车', '旅行车', '皮卡']) && eq(column(table, 'sub').slice(0, 2), ['上次连接', '未在投屏'])
    && eq(column(table, 'buttons'), [['开始投屏（灰）'], ['开始投屏（灰）'], ['停止投屏']]) && eq(table[2].links, ['wifi*']) && table[2].opens === false,
    '车机表 · 正在连一台的热点：别的车机的按钮是灰的，正在办的那一行点不进去', JSON.stringify(table));
  // 连上了、它在网络上露面了：这一行上到搜到的那一段（别的按钮这时都是灰的），接着投
  await page.eval(`(() => { live.advance(12000); live.emit(); return 1; })()`);
  await painted();
  table = await carTable();
  check(eq(column(table, 'name'), ['皮卡', '我的车', '旅行车']) && table[0].sub.startsWith('正在投屏') && eq(table[0].links, ['wifi*'])
    && eq(column(table, 'buttons').slice(1), [['开始投屏（灰）'], ['开始投屏（灰）']]) && eq(column(table, 'dot').slice(1), [false, false]),
    '车机表：连上之后那一台上到搜到的那一段、接着投；别的车机留在表里、没有绿点、按钮是灰的', JSON.stringify(table));
  await tableFrozen('carlist-asking');
  table = await carTable();
  check(eq(column(table, 'buttons'), [['停止投屏'], ['开始投屏（灰）'], ['开始投屏（灰）']]) && eq(table[0].links, ['bluetooth*']) && table[0].sub === '正在获取车机热点',
    '车机表 · 正经蓝牙向一台要热点：蓝牙图标点亮，别的车机的按钮是灰的', JSON.stringify(table));
  await tableFrozen('carlist-live');
  table = await carTable();
  check(eq(column(table, 'name'), ['我的车', '越野车', '旅行车', '皮卡']) && table[0].sub.startsWith('正在投屏') && eq(table[0].links, ['wifi*'])
    && eq(column(table, 'buttons').slice(1), [['开始投屏（灰）'], ['开始投屏（灰）'], ['开始投屏（灰）']]) && eq(column(table, 'dot').slice(1), [true, false, false])
    && eq(column(table, 'sub').slice(1), ['未在投屏', '未在投屏', '未在投屏']) && column(table, 'footer').every((x) => !x.includes(tableHint)),
    '车机表 · 正在投屏：投着的那一台 Wi‑Fi 图标点亮；别的车机留在表里、按钮是灰的，没搜到的不下「未发现」的结论、下面不说怎么办', JSON.stringify(table));
  // 停下的那一下：行不挪，不当场改口「未发现」（投着的时候蓝牙没在听）；从这一刻起重新找满一轮才写
  await page.eval(`(() => { live.advance(2000); live.act('stop', {}, copyOf(prefs.lang)); live.emit(); return 1; })()`);
  await painted();
  const tableAfterStop = await carTable();
  await page.eval(`(() => { live.advance(20000); live.emit(); return 1; })()`);
  await painted();
  table = await carTable();
  check(eq(column(tableAfterStop, 'name'), ['我的车', '越野车', '旅行车', '皮卡']) && eq(column(tableAfterStop, 'sub').slice(2), ['未在投屏', '未在投屏']) && eq(column(tableAfterStop, 'buttons'), [['开始投屏'], ['开始投屏'], ['开始投屏'], ['开始投屏']])
    && eq(column(table, 'name'), ['我的车', '越野车', '旅行车', '皮卡']) && eq(column(table, 'sub').slice(2), ['未发现', '未发现']),
    '车机表：停下的那一下行不挪、按钮都点得了、没搜到的不当场改口；重新找满一轮才写「未发现」', JSON.stringify([tableAfterStop, table]));
  // 说了「未找到车机」之后蓝牙听到了它：那一句不再是真话，翻回「蓝牙已发现」和「开始投屏」
  await tableFrozen('carlist-heard-after-not-found');
  const flipped = (await carTable())[0];
  await page.eval(`(() => { live.world.bleCar = null; live.emit(); return 1; })()`);
  await painted();
  const notFound = (await carTable())[0];
  check(eq([flipped.sub, flipped.dot, flipped.links, flipped.buttons, flipped.footer], ['蓝牙已发现', true, ['bluetooth'], ['开始投屏'], ''])
    && eq([notFound.sub, notFound.buttons, notFound.footer], ['未找到车机', ['重试'], '请确认车机已开机并在附近。']),
    '车机表：「未找到车机」之后蓝牙听到了它，那一行翻回「蓝牙已发现」和「开始投屏」；没听到时照旧是「未找到车机」和「重试」', JSON.stringify([flipped, notFound]));
  // 一台都没记过、网络上也没发现，蓝牙里听到一台：认不出是谁，摆在最前面一组，没有车机页可进
  await tableFrozen('carlist-first-bt');
  table = await carTable();
  check(table.length === 1 && eq([table[0].sub, table[0].dot, table[0].links, table[0].buttons, table[0].opens, table[0].footer],
    ['蓝牙已发现', true, ['bluetooth'], ['开始投屏'], false, '开始投屏后，将通过蓝牙获取车机热点并连接。']),
    '车机表 · 一台都没记过、蓝牙里搜到一台：摆在最前面一组，绿点、蓝牙图标，点不进去', JSON.stringify(table));
  // 蓝牙里听到的认得出是哪一台用过的车机：亮的是它自己那一行，不算到上次用的那一台名下，最前面也不另摆一组；听到的那一台
  // 有主了，别的车机照样说得了「未发现」
  await tableFrozen('carlist-known-bt');
  table = await carTable();
  check(eq(column(table, 'name'), ['旅行车', '我的车', '皮卡']) && eq(column(table, 'sub'), ['蓝牙已发现', '上次连接 · 未发现', '未发现'])
    && eq(column(table, 'dot'), [true, false, false]) && eq(column(table, 'links'), [['bluetooth'], [], []]) && eq(column(table, 'footer'), ['', '', tableHint])
    && eq(column(table, 'buttons'), [['开始投屏'], ['开始投屏'], ['开始投屏']]),
    '车机表 · 蓝牙里搜到的认得出是哪一台：亮的是它自己那一行（绿点、蓝牙图标、「蓝牙已发现」）；上次用的那一台照样说得了「未发现」', JSON.stringify(table));
  // 认不出的照旧算在上次用的那一台名下
  await page.eval(`(() => { live.world.bleKnown = false; live.emit(); return 1; })()`);
  await painted();
  const unknownHeard = await carTable();
  check(eq(column(unknownHeard, 'name'), ['我的车', '旅行车', '皮卡']) && eq(column(unknownHeard, 'sub'), ['蓝牙已发现', '未发现', '未发现']) && eq(column(unknownHeard, 'dot'), [true, false, false]),
    '车机表 · 蓝牙里搜到的认不出是哪一台：照旧算在上次用的那一台名下', JSON.stringify(unknownHeard));
  // 点认出来的那一台（名下没存热点）：经蓝牙向它要，那一行原地换字、蓝牙图标点亮，别的车机的按钮灰着
  await tableFrozen('carlist-known-bt');
  await click(`#ios .content [data-act="join-cast"][data-id="easyconn.reverse|HU-0003"]`, '旅行车的「开始投屏」');
  await page.eval(`(() => { live.advance(1500); live.emit(); return 1; })()`);
  await painted();
  const askingKnown = await carTable();
  check(eq(askingKnown[0].links, ['bluetooth*']) && eq(askingKnown[0].buttons, ['停止投屏']) && eq(column(askingKnown, 'buttons').slice(1), [['开始投屏（灰）'], ['开始投屏（灰）']]),
    '车机表：点认出来的那一台，经蓝牙向它要热点——那一行原地换字、蓝牙图标点亮，别的车机的按钮灰着', JSON.stringify(askingKnown));
  // 一台车两路都搜到着：两个图标都画、蓝牙在前；那一句照网络上发现的说，旁白说的是能直接投的那一路
  await tableFrozen('carlist-both');
  table = await carTable();
  check(eq(column(table, 'links'), [['bluetooth', 'wifi'], ['wifi'], [], []]) && table[0].sub === '上次连接' && table[0].label === '我的车，Wi‑Fi 已发现，上次连接'
    && eq(column(table, 'sub').slice(2), ['未发现', '未发现']),
    '车机表 · 一台车两路都搜到：两个图标都画、蓝牙在前，那一句照网络上发现的说', JSON.stringify(table));
  // 正在投、和车机的蓝牙连接还留着：两个图标都在，点亮的是正在用的 Wi‑Fi
  await tableFrozen('carlist-live-both');
  table = await carTable();
  check(eq(table[0].links, ['bluetooth', 'wifi*']) && eq(table[0].buttons, ['停止投屏']),
    '车机表 · 正在投屏、蓝牙也连着：两个图标都在，点亮的是 Wi‑Fi', JSON.stringify(table));
  // ---- 「添加车机」（= BluetoothCarHome.addCar + AddCarSheet + CastController.castToANewCar）----
  // 首页车机那几组下面的那一行：平常点得了；有车机在投、在办时是灰的
  const addCarRow = () => page.eval(`(() => { const b = document.querySelector('#ios-main .content .add-car-group [data-act="add-car"]'); return b ? [b.innerText.trim(), b.disabled] : null; })()`);
  const addCarWhen = {};
  for (const preset of ['carlist', 'carlist-live', 'carlist-asking', 'carlist-first-bt']) { await tableFrozen(preset); addCarWhen[preset] = await addCarRow(); }
  check(eq(addCarWhen, { carlist: ['添加车机', false], 'carlist-live': ['添加车机', true], 'carlist-asking': ['添加车机', true], 'carlist-first-bt': ['添加车机', false] }),
    '「添加车机」那一行：摆在车机那几组下面，一台都没记过时也摆；有车机在投、经蓝牙要着热点时是灰的', JSON.stringify(addCarWhen));
  // 点开是表单：两栏和热点那张表单一个样子，两样都填了「开始投屏」才点得了；填的不对说哪里不对；取消了什么都没变
  const addCarSheet = () => page.eval(`(() => { const sh = document.querySelector('#ios .sheet'); if (!sh) return null; const start = sh.querySelector('[data-act="add-car-start"]'), problem = sh.querySelector('[data-add-car-problem]');
    return { title: sh.querySelector('.nav-title')?.innerText.trim(), start: [start?.innerText.trim() ?? null, start?.disabled ?? null], fields: [...sh.querySelectorAll('input')].map((i) => [i.type, i.value, i.placeholder]),
      problem: problem && problem.style.display !== 'none' ? problem.innerText.trim() : null, footer: sh.querySelector('.gf')?.innerText.trim().split('\\n').at(-1) ?? null }; })()`);
  const typeInto = (field, value) => page.eval(`(() => { const i = document.querySelector('#ios .sheet [data-add-car="${field}"]'); i.value = ${JSON.stringify(value)}; i.dispatchEvent(new Event('input', { bubbles: true })); return 1; })()`);
  await tableFrozen('carlist-first-bt');
  await click(`#ios-main .content [data-act="add-car"]`, '「添加车机」那一行');
  const blankForm = await addCarSheet();
  await typeInto('name', 'Car-AP-0001');
  const nameOnly = (await addCarSheet()).start;
  await typeInto('password', 'short');
  const tooShort = await addCarSheet();
  await typeInto('password', 'car-pass-0001');
  await typeInto('name', 'Car-AP-0001 ');
  const spaced = await addCarSheet();
  check(eq(blankForm, { title: '添加车机', start: ['开始投屏', true], fields: [['text', '', '必填'], ['password', '', '此热点的密码']], problem: null, footer: '填写车机热点的名称和密码。CastLink 将连接该热点并查找车机。' })
    && eq(nameOnly, ['开始投屏', true]) && tooShort.start[1] === true && !!tooShort.problem && spaced.start[1] === false && !!spaced.problem,
    '「添加车机」的表单：名称、密码两栏，两样都填了「开始投屏」才点得了；密码太短点不了、说哪里不对；名称末尾带空白只提醒', JSON.stringify([blankForm, nameOnly, tooShort, spaced]));
  await click(`#ios .sheet [data-act="sheet-cancel"]`, '表单的「取消」');
  check((await page.eval(`!document.querySelector('#ios .sheet') && !live.ui.adding && !live.ui.addCarDraft && Object.keys(live.store.wifis ?? {}).length === 0`)) === true, '「添加车机」的表单点「取消」：收起，什么都没变');
  // 两样都填了点「开始投屏」：表单收起，首页多一行暂定的——找到车机之前叫「车机」（不叫填的热点名称），正在连那个热点；
  // 「添加车机」那一行这时是灰的，不另画「正在搜索车机」
  await tableFrozen('add-car-form');
  await click(`#ios .sheet [data-act="add-car-start"]`, '表单里的「开始投屏」');
  await page.eval(`(() => { live.advance(1200); live.emit(); return 1; })()`);
  await painted();
  const addingHome = await page.eval(`(() => ({ sheet: !!document.querySelector('#ios .sheet'), rows: [...document.querySelectorAll('#ios-main .content .home-row')].map((r) => { const g = r.closest('.group');
    return [r.querySelector('.nm, .t')?.innerText.trim(), r.querySelector('.s')?.innerText.trim(), [...g.querySelectorAll('button.btn-row')].map((b) => b.innerText.trim()).join(), r.tagName]; }),
    searching: document.querySelector('#ios-main .content').innerText.includes('正在搜索车机') }))()`);
  check(addingHome.sheet === false && eq(addingHome.rows, [['车机', '正在连接车机热点（1 / 30 秒）', '停止投屏', 'DIV']]) && addingHome.searching === false && eq(await addCarRow(), ['添加车机', true])
    && !(await page.eval(`document.querySelector('#ios-main .content').innerText`)).includes('Car-AP-0001'),
    '「添加车机」点了「开始投屏」：表单收起，首页那一行先叫「车机」、正在连那个热点、给「停止投屏」；填的热点名称不上首页；「添加车机」那一行是灰的，不另画「正在搜索车机」', JSON.stringify(addingHome));
  // 手机连上了那个热点、正在那张网上找车机：那一行照平常正在连的说
  await page.eval(`(() => { live.advance(1500); live.emit(); return 1; })()`);
  await painted();
  table = await carTable();
  check(table.length === 1 && table[0].name === '车机' && table[0].sub === '正在连接' && eq(table[0].buttons, ['停止投屏']) && eq(table[0].links, ['wifi*']),
    '「添加车机」手机连上了那个热点、正在找车机：那一行写「正在连接」，Wi‑Fi 图标点亮', JSON.stringify(table));
  // 在那张网上找到车机：那一行换成车机自己的名字、投起来；手填的那一组记到它名下，它进了用过的车机；上回填的不再留着
  await page.eval(`(() => { live.advance(2000); live.advance(1700); live.advance(6000); live.emit(); return 1; })()`);
  await painted();
  table = await carTable();
  const addedCar = await page.eval(`({ wifi: live.store.wifis?.['easyconn.reverse|HU-0001'] ?? null, cars: (live.store.cars ?? []).map((c) => c.name), draft: live.ui.addCarDraft ?? null, adding: live.ui.adding ?? null })`);
  check(table.length === 1 && table[0].name === '我的车' && table[0].sub.startsWith('正在投屏') && eq(table[0].buttons, ['停止投屏'])
    && eq(addedCar, { wifi: { name: 'Car-AP-0001', password: 'car-pass-0001' }, cars: ['我的车'], draft: null, adding: null }),
    '「添加车机」找到了车机：那一行换成车机自己的名字、投起来；手填的热点记到它名下，它进了用过的车机；上回填的不再留着', JSON.stringify([table, addedCar]));
  // 填的对不上哪一台车机的热点：等满时限「未找到车机」，按钮是灰的「开始投屏」，什么都不存；再点「添加车机」表单带着上回填的
  await tableFrozen('add-car-not-found');
  const notAdded = await page.eval(`(() => { const r = document.querySelector('#ios-main .content .home-row'), g = r?.closest('.group');
    return { row: r ? [r.querySelector('.nm, .t')?.innerText.trim(), r.querySelector('.s')?.innerText.trim(), [...g.querySelectorAll('button.btn-row')].map((b) => b.innerText.trim() + (b.disabled ? '（灰）' : '')).join(), g.querySelector('.gf')?.innerText.trim() ?? ''] : null,
      kept: [Object.keys(live.store.wifis ?? {}).length, (live.store.cars ?? []).length],
      below: [...document.querySelectorAll('#ios-main .content section.group')].filter((x) => !x.querySelector('.home-row')).map((x) => x.querySelector('.t')?.innerText.trim() ?? '') }; })()`);
  await click(`#ios-main .content [data-act="add-car"]`, '没找到之后再点「添加车机」');
  const refilled = (await addCarSheet()).fields.map((f) => f[1]);
  check(eq(notAdded, { row: ['车机', '未找到车机', '开始投屏（灰）', ''], kept: [0, 0], below: ['添加车机', '扫描整个网段', '手动连接'] }) && eq(refilled, ['Car-AP-9999', 'car-pass-9999']),
    '「添加车机」没找到车机：那一行写「未找到车机」，按钮是灰的、下面不另说话，不另画「正在搜索车机」，什么都不存；再点「添加车机」，表单带着上回填的', JSON.stringify([notAdded, refilled]));
  // 正在连的时候点「停止投屏」：那一行没有了，算一次人工断开
  await tableFrozen('add-car-joining');
  await click(`#ios-main .content [data-act="add-cancel"]`, '暂定那一行的「停止投屏」');
  check((await page.eval(`!live.ui.adding && live.manualDisconnect?.kind === 'stop' && !document.querySelector('#ios-main .content .home-row')`)) === true && eq(await addCarRow(), ['添加车机', false]),
    '「添加车机」正在连的时候点「停止投屏」：那一行没有了，算一次人工断开；「添加车机」那一行又点得了');
  await load('preset=add-car-form&lang=en&speed=0');
  const addCarEnglish = await addCarSheet();
  check(addCarEnglish?.title === 'Add a Car' && eq(addCarEnglish.start, ['Start Casting', false]) && addCarEnglish.footer === 'Enter the name and password of the car’s hotspot. CastLink will join it and look for the car.',
    '「添加车机」的表单，英文', JSON.stringify(addCarEnglish));
  // 一次只办一台在原来那一套里也算数（= CastPresentation.carsAtHome）：最前面那一组正经蓝牙向车机要热点时，清单里别的车机的
  // 「开始投屏」是灰的；那一组没在办时不拦
  await tableFrozen('ble-car');
  await page.eval(`(() => { live.setCarOnline('family', true); live.advance(600); live.emit(); return 1; })()`);
  await painted();
  const otherStart = () => page.eval(`(() => { const b = document.querySelector('#ios .content [data-act="cast-pick"]'); return b ? [b.innerText.trim(), b.disabled] : null; })()`);
  const beforeAsking = await otherStart();
  await click(`#ios .content [data-act="ble-start"]`, '蓝牙那一组的「开始投屏」');
  await page.eval(`(() => { live.advance(300); live.emit(); return 1; })()`);
  await painted();
  const whileAsking = await otherStart();
  check(eq(beforeAsking, ['开始投屏', false]) && eq(whileAsking, ['开始投屏', true]),
    '最前面那一组正经蓝牙向车机要热点时，清单里别的车机的「开始投屏」是灰的；没在办时点得了', JSON.stringify([beforeAsking, whileAsking]));
  // 详情页同一条规矩：那一组正办着时，点进别的车机的详情不给「开始投屏」；停了又给
  const detailStart = () => page.eval(`!!document.querySelector('#ios .content [data-act="cast-pick"]')`);
  await click(`#ios .content .home-row[data-act="open-session"]`, '别的车机的名字那一行');
  const pageWhileAsking = await detailStart();
  await click(`#ios [data-act="back"]`, '返回首页');
  await page.eval(`(() => { live.advance(1500); live.act('ble-cancel', {}, copyOf(prefs.lang)); live.emit(); return 1; })()`);
  await painted();
  await click(`#ios .content .home-row[data-act="open-session"]`, '别的车机的名字那一行');
  const pageAfterStop = await detailStart();
  check(pageWhileAsking === false && pageAfterStop === true, '最前面那一组正办着时，别的车机的详情里不给「开始投屏」；那一组停了又给', JSON.stringify([pageWhileAsking, pageAfterStop]));
  await load('preset=list&speed=0');

  // 原型里只留定下的这一版：页面上没有版本切换、没有对照页
  await page.goto(`file://${root}/mockups/index.html#preset=list`);
  await page.waitFor(`document.querySelector('#ios-main .content') !== null`, { what: '默认打开的原型' });
  const versions = await page.eval(`[!!document.querySelector('[data-pref="ver"]'), document.querySelector('.intro').innerText.includes('compare.html'), 'ver' in prefs]`);
  check(versions.every((x) => x === false), '原型只有现在这一版：没有版本切换、对照页和版本参数', JSON.stringify(versions));

  check(page.exceptions.length === 0, '页面没有未捕获异常', page.exceptions.join('\n'));
  const errors = page.console.filter((l) => l.startsWith('[error]'));
  check(errors.length === 0, '控制台没有报错', errors.join('\n'));
  await page.close();
} finally {
  await chrome.close();
}

if (failures.length) {
  console.log(`✗ ${checks} 项里 ${failures.length} 项没过：\n- ` + failures.join('\n- '));
  process.exit(1);
}
console.log(`✓ 原型自检 ${checks} 项全部通过；截图在 ${shots}`);
