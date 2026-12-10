#!/usr/bin/env node
// 浏览器接收端端到端验证：真 `castlink-preview` 服务（真 TCP / HTTP / WebSocket）+ 真 Chrome（无头）。
//
// Swift 单测里的「虚拟浏览器」不解码，所以「浏览器到底能不能播、画面对不对、触控落点对不对」
// 只能在这里验证。测试图样把帧序号编码进画面（左半灰度 = N%16，右半灰度 = N/16），
// 脚本从页面像素读回序号，于是能精确断言「此刻屏幕上是第几帧」。
//
// 用法：
//   node Tools/browser-e2e/run.mjs                 # 全部用例
//   node Tools/browser-e2e/run.mjs --only mse      # 名字含 mse 的用例
//   node Tools/browser-e2e/run.mjs --out /tmp/shots  # 截图/产物输出目录
//   node Tools/browser-e2e/run.mjs --only demo-1080p60 --demo-seconds 300  # 长时间收流：demo-* 用例各跑 300 秒
//   node Tools/browser-e2e/run.mjs --only color-streams --streams-dir <目录>  # 真编码器的码流（不在仓库里）
//
// 依赖：Node ≥ 22、ffmpeg + ffprobe（带 libx264）、Google Chrome / Chromium（可用 CHROME_BIN 指定）。
// 被测二进制默认 `swift build --product castlink-preview` 现编，也可用 CASTLINK_PREVIEW_BIN 指定。
import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { connect as connectTCP, createServer as createTCPServer } from 'node:net';
import { networkInterfaces, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { launchChrome, sleep } from './cdp.mjs';
import { start as watchCrowding } from './crowding.mjs';

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const argv = process.argv.slice(2);
const option = (name) => { const at = argv.indexOf(name); return at >= 0 ? argv[at + 1] : undefined; };
const only = option('--only');
const demoSeconds = Number(option('--demo-seconds')) || undefined;
const work = mkdtempSync(join(tmpdir(), 'castlink-e2e-'));
const out = option('--out') || work;
mkdirSync(out, { recursive: true });

const FRAMES = 90, FPS = 30, W = 320, H = 240;
// 视口 1280x800 里放 320x240 的画面：页面默认不拉大——一个画面像素一个屏幕像素，摆在正中（左上角在 480,280），
// 四周留黑。视口放不下画面时才等比缩小（见 `nativeSized`）。
const VIEW = { w: 1280, h: 800 };
const CONTENT = { w: W, h: H, l: Math.floor((VIEW.w - W) / 2), t: Math.floor((VIEW.h - H) / 2) };
const at = (nx, ny) => ({ x: CONTENT.l + nx * CONTENT.w, y: CONTENT.t + ny * CONTENT.h });

/** 把一幅 w×h 的画面等比放进视口并居中：内容区的位置与大小（CSS 像素），以及画面内归一化坐标对应的页面坐标。 */
function fitted(view, w, h) {
  const scale = Math.min(view.w / w, view.h / h);
  const content = { w: w * scale, h: h * scale, l: (view.w - w * scale) / 2, t: (view.h - h * scale) / 2 };
  return { view, content, at: (nx, ny) => ({ x: content.l + nx * content.w, y: content.t + ny * content.h }) };
}

/**
 * 「原始大小」的摆法：一个画面像素正好一个屏幕像素，居中，左上角落在整的屏幕像素上；窗口（屏幕像素）放不下
 * 就和 `fitted` 一样等比缩小。`view` 是 CSS 像素，`ratio` 是设备像素比。
 */
function nativeSized(view, ratio, w, h) {
  const vw = Math.round(view.w * ratio), vh = Math.round(view.h * ratio);
  if (w > vw || h > vh) return { ...fitted(view, w, h), native: false };
  const content = { w: w / ratio, h: h / ratio, l: Math.floor((vw - w) / 2) / ratio, t: Math.floor((vh - h) / 2) / ratio };
  return { view, content, native: true, at: (nx, ny) => ({ x: content.l + nx * content.w, y: content.t + ny * content.h }) };
}

class CheckFailed extends Error {}
function check(condition, message) { if (!condition) throw new CheckFailed(message); }
/** 看帧率的检查没过，可是那几秒机器上别人正忙：量出来的是机器，不是页面——没法判，等闲了补跑（见 crowding.mjs）。 */
class TooCrowded extends Error {}
function near(a, b, tolerance = 0.004) { return Math.abs(a - b) <= tolerance; }

// ---------- 被测二进制与测试码流 ----------

function previewBinary() {
  if (process.env.CASTLINK_PREVIEW_BIN) return process.env.CASTLINK_PREVIEW_BIN;
  console.log('· 构建 castlink-preview …');
  // 依赖版本锁定在 Package.resolved 中，禁止构建时自动联网重新解析依赖。
  execFileSync('swift', ['build', '--disable-automatic-resolution', '--product', 'castlink-preview'],
    { cwd: repo, stdio: ['ignore', 'ignore', 'inherit'] });
  const binPath = execFileSync('swift', ['build', '--disable-automatic-resolution', '--show-bin-path'],
    { cwd: repo, encoding: 'utf8' }).trim();
  return join(binPath, 'castlink-preview');
}

/** 帧序号图样：无 B 帧、每秒一个 IDR、接近无损（灰度要能精确读回）。 */
function makeClip(path, fps = FPS, frames = FRAMES) {
  const pattern = `color=c=black:s=${W}x${H}:r=${fps},format=yuv420p,` +
    `geq=lum='if(lt(X,W/2),16+mod(N,16)*12,16+floor(N/16)*12)':cb=128:cr=128`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', pattern, '-frames:v', String(frames),
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(fps),
    '-crf', '10', '-x264-params', 'scenecut=0', '-f', 'h264', path]);
}

/**
 * 四角带标记的静止图样：中间灰，左上最亮、右上次之、左下再次、右下最暗。
 * 用来从截图上核对「画面被画在窗口的哪一块、有没有翻转」，不依赖页面自己报的数。
 */
const MARKER_LUMA = { topLeft: 235, topRight: 180, bottomLeft: 120, bottomRight: 60, middle: 128 };
function makeMarkerClip(path, w, h, frames = 30) {
  const m = MARKER_LUMA;
  const lum = `if(lt(X,W/8)*lt(Y,H/8),${m.topLeft},if(gte(X,7*W/8)*lt(Y,H/8),${m.topRight},` +
    `if(lt(X,W/8)*gte(Y,7*H/8),${m.bottomLeft},if(gte(X,7*W/8)*gte(Y,7*H/8),${m.bottomRight},${m.middle}))))`;
  const pattern = `color=c=black:s=${w}x${h}:r=${FPS},format=yuv420p,geq=lum='${lum}':cb=128:cr=128`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', pattern, '-frames:v', String(frames),
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(FPS),
    '-crf', '10', '-x264-params', 'scenecut=0', '-f', 'h264', path]);
}

/**
 * 四角标记之外，中间一块是一个像素宽的竖条纹（一列亮、一列暗）：画面要是被缩放过，条纹就糊成一片灰；
 * 一个画面像素正好一个屏幕像素时，截图里相邻两列还是一亮一暗。整幅都比黑边亮，外接矩形仍然是画面那一块。
 */
function makeStripedMarkerClip(path, w, h, frames = 30) {
  const m = MARKER_LUMA;
  const stripes = `if(gte(X,W/4)*lt(X,3*W/4)*gte(Y,H/4)*lt(Y,3*H/4),if(mod(X,2),220,40),${m.middle})`;
  const lum = `if(lt(X,W/8)*lt(Y,H/8),${m.topLeft},if(gte(X,7*W/8)*lt(Y,H/8),${m.topRight},` +
    `if(lt(X,W/8)*gte(Y,7*H/8),${m.bottomLeft},if(gte(X,7*W/8)*gte(Y,7*H/8),${m.bottomRight},${stripes}))))`;
  const pattern = `color=c=black:s=${w}x${h}:r=${FPS},format=yuv420p,geq=lum='${lum}':cb=128:cr=128`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', pattern, '-frames:v', String(frames),
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(FPS),
    '-crf', '4', '-x264-params', 'scenecut=0', '-f', 'h264', path]);
}

/** 帧序号图样，尺寸可指定（「码流中途换尺寸」用）。 */
function makeSizedClip(path, w, h, frames) {
  const pattern = `color=c=black:s=${w}x${h}:r=${FPS},format=yuv420p,` +
    `geq=lum='if(lt(X,W/2),16+mod(N,16)*12,16+floor(N/16)*12)':cb=128:cr=128`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', pattern, '-frames:v', String(frames),
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(FPS),
    '-crf', '10', '-x264-params', 'scenecut=0', '-f', 'h264', path]);
}

/** 帧序号图样，整条码流只有开头一个关键帧（真手机平时就是这样：不要就不出关键帧）。 */
function makeLongGroupClip(path, frames) {
  const pattern = `color=c=black:s=${W}x${H}:r=${FPS},format=yuv420p,` +
    `geq=lum='if(lt(X,W/2),16+mod(N,16)*12,16+mod(floor(N/16),16)*12)':cb=128:cr=128`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', pattern, '-frames:v', String(frames),
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(frames),
    '-keyint_min', String(frames), '-crf', '10', '-x264-params', 'scenecut=0', '-f', 'h264', path]);
}

/**
 * 色条：十条竖条，颜色已知。RGB 按指定的矩阵（bt601 / bt709）转成 YUV 再编码，
 * 码流里的颜色说明由 `tags` 定（[原色, 传递特性, 矩阵]，取 H.264 的编号；2 = 不说明）。
 */
const COLOR_BARS = [[255, 255, 255], [255, 255, 0], [0, 255, 255], [0, 255, 0], [255, 0, 255], [255, 0, 0], [0, 0, 255],
  [128, 128, 128], [224, 172, 140], [64, 150, 230]];
function makeColorBars(path, w, h, matrix, tags) {
  const hex = (c) => '0x' + c.map((v) => v.toString(16).padStart(2, '0')).join('');
  const inputs = COLOR_BARS.flatMap((c) => ['-f', 'lavfi', '-i', `color=c=${hex(c)}:s=${w / COLOR_BARS.length}x${h}:r=${FPS},format=rgb24`]);
  const graph = `hstack=inputs=${COLOR_BARS.length},scale=out_color_matrix=${matrix}:out_range=tv:flags=neighbor,format=yuv420p`;
  execFileSync('ffmpeg', ['-v', 'error', '-y', ...inputs, '-filter_complex', graph, '-frames:v', '30',
    '-c:v', 'libx264', '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-bf', '0', '-g', String(FPS), '-crf', '4',
    '-x264-params', 'scenecut=0',
    '-bsf:v', `h264_metadata=colour_primaries=${tags[0]}:transfer_characteristics=${tags[1]}:matrix_coefficients=${tags[2]}`,
    '-f', 'h264', path]);
}

/** 截图解成 RGB 像素（借 ffmpeg，不另加依赖）。 */
function readPixels(png) {
  const [width, height] = execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries',
    'stream=width,height', '-of', 'csv=p=0', png], { encoding: 'utf8' }).trim().split(',').map(Number);
  const data = execFileSync('ffmpeg', ['-v', 'error', '-i', png, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
    { maxBuffer: 256 * 1024 * 1024 });
  check(data.length === width * height * 3, `截图像素数对不上：${data.length} vs ${width}x${height}`);
  return { width, height, red: (x, y) => data[(Math.round(y) * width + Math.round(x)) * 3] };
}

/** 截图里比 `threshold` 亮的像素的外接矩形（设备像素；右、下为含边界的最后一列 / 行 + 1）。 */
function brightBox(image, threshold = 24) {
  let l = image.width, t = image.height, r = -1, b = -1;
  for (let y = 0; y < image.height; y++) {
    for (let x = 0; x < image.width; x++) {
      if (image.red(x, y) > threshold) { if (x < l) l = x; if (x > r) r = x; if (y < t) t = y; if (y > b) b = y; }
    }
  }
  return { l, t, r: r + 1, b: b + 1 };
}

// ---------- 起服务 ----------

/** `stdin` 给 'pipe' 时标准输入留着不关也不写：配 `--h264 -` 就是一路「开了头、一直不出画面」的内容源。 */
function startServer(bin, extra, fps = FPS, stdin = 'ignore') {
  return new Promise((resolveReady, rejectReady) => {
    const child = spawn(bin, ['serve', '--events-json', '--fps', String(fps), ...extra], { stdio: [stdin, 'pipe', 'pipe'] });
    const server = { child, port: 0, sent: new Map(), keys: [], touches: [], keyframeRequests: 0, viewers: new Map(), reports: [], formats: [], restarts: [], stderr: '', exited: false };
    child.stderr.on('data', (chunk) => { server.stderr = (server.stderr + chunk).slice(-8000); });
    createInterface({ input: child.stdout }).on('line', (line) => {
      let event; try { event = JSON.parse(line); } catch { return; }
      if (event.event === 'listening') { server.port = event.port; resolveReady(server); }
      else if (event.event === 'frame') { server.sent.set(event.n, event.t); if (event.key) server.keys.push({ n: event.n, at: Date.now() }); }
      else if (event.event === 'touch') server.touches.push(event);
      else if (event.event === 'keyframeRequest') server.keyframeRequests++;
      else if (event.event === 'format') server.formats.push({ width: event.width, height: event.height, at: Date.now() });
      else if (event.event === 'restart') server.restarts.push({ width: event.width, height: event.height, at: Date.now() });
      // 同一个浏览器的两个标签页自报的 viewer 相同（存在本地存储里），所以连解码路径一起当键。
      else if (event.event === 'viewer') { server.viewers.set(`${event.viewer} ${event.decoder}`, event); server.reports.push(event); }
    });
    child.once('exit', (code) => { server.exited = true; rejectReady(new Error(`castlink-preview 提前退出（${code}）：\n${server.stderr}`)); });
    server.stop = () => new Promise((done) => {
      if (server.exited) return done();
      child.once('exit', done);
      child.kill('SIGTERM');
      setTimeout(() => { try { child.kill('SIGKILL'); } catch {} }, 3000);
    });
    setTimeout(() => rejectReady(new Error('castlink-preview 10 秒内没有开始监听')), 10000);
  });
}

async function waitUntil(predicate, what, timeout = 10000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) { if (predicate()) return; await sleep(20); }
  throw new CheckFailed(`等待超时：${what}`);
}

// ---------- 页面探针：每个动画帧读一次「屏幕上是第几帧」 ----------

const PROBE = `(function(){
  if (window.__probe) return;
  var c = document.createElement('canvas'); c.width = 32; c.height = 24;
  var g = c.getContext('2d', { willReadFrequently: true });
  var seen = [], last = -1;
  function read() {
    var s = window.__castlink && window.__castlink.stats();
    if (!s || !s.haveVideo) return -1;
    var el = document.getElementById(s.decoder === 'mse' ? 'mv' : 'v');
    try { g.drawImage(el, 0, 0, 32, 24); } catch (e) { return -1; }
    var l = g.getImageData(8, 12, 1, 1).data[0], r = g.getImageData(24, 12, 1, 1).data[0];
    return Math.round(l / 13.97) + 16 * Math.round(r / 13.97);
  }
  function tick() { var i = read(); if (i >= 0 && i !== last) { last = i; seen.push([i, Date.now()]); } requestAnimationFrame(tick); }
  requestAnimationFrame(tick);
  window.__probe = { read: read, seen: seen };
})();`;

// 音频探针：把所有接到扬声器的节点同时接到一个分析节点上，供脚本读回实际送去播放的波形。
const AUDIO_TAP = `(function(){
  var connect = AudioNode.prototype.connect;
  AudioNode.prototype.connect = function(target){
    if (target instanceof AudioDestinationNode && !this.__isTap) {
      var ctx = this.context;
      if (!ctx.__tap) {
        var tap = ctx.createAnalyser(); tap.fftSize = 8192; tap.__isTap = true;
        var mute = ctx.createGain(); mute.gain.value = 0; mute.__isTap = true;
        connect.call(tap, mute); connect.call(mute, ctx.destination);  // 接到输出上才会被渲染，音量为 0
        ctx.__tap = tap; window.__audioTap = tap;
      }
      connect.call(this, ctx.__tap);
    }
    return connect.apply(this, arguments);
  };
  window.__audioWave = function(){
    var tap = window.__audioTap; if (!tap) return null;
    var n = tap.fftSize, data = new Float32Array(n); tap.getFloatTimeDomainData(data);
    var peak = 0, crossings = 0, maxStep = 0;
    for (var i = 0; i < n; i++) {
      peak = Math.max(peak, Math.abs(data[i]));
      if (i > 0) { maxStep = Math.max(maxStep, Math.abs(data[i] - data[i-1])); if (data[i-1] < 0 && data[i] >= 0) crossings++; }
    }
    return { peak: peak, hz: crossings * tap.context.sampleRate / n, maxStep: maxStep, sampleRate: tap.context.sampleRate };
  };
})();`;

async function openPage(chrome, url, extraScript = '') {
  const page = await chrome.newPage();
  await page.send('Page.addScriptToEvaluateOnNewDocument', { source: PROBE + extraScript });
  await page.goto(url);
  return page;
}

const stats = (page) => page.eval('window.__castlink.stats()');

function percentile(sorted, p) { return sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * p))]; }

/** 循环码流下的「内容新鲜度」：屏幕上的帧比服务端刚发出的帧落后几帧（按画面内容算，不信播放器自报）。 */
async function liveGapFrames(page, server, frames = FRAMES) {
  const shown = await page.eval('window.__probe.read()');
  const lastSent = Math.max(...server.sent.keys());
  return shown < 0 ? Infinity : ((lastSent % frames) - shown + frames) % frames;
}

// ---------- 用例 ----------

/** 离线：复用器产物过独立的解复用器 + 解码器（ffprobe / ffmpeg），并与原始基本流逐帧比对。 */
async function offlineMux({ bin, clip }) {
  const mp4 = join(work, 'clip.mp4');
  execFileSync(bin, ['mux', clip, mp4, '--fps', String(FPS)], { stdio: ['ignore', 'ignore', 'pipe'] });
  const probe = JSON.parse(execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-count_frames',
    '-show_entries', 'stream=codec_name,codec_tag_string,width,height,nb_read_frames', '-of', 'json', mp4], { encoding: 'utf8' })).streams[0];
  check(probe.codec_name === 'h264' && probe.codec_tag_string === 'avc1', `ffprobe 应识别为 avc1/h264：${JSON.stringify(probe)}`);
  check(probe.width === W && probe.height === H, `宽高应为 ${W}x${H}：${probe.width}x${probe.height}`);
  check(Number(probe.nb_read_frames) === FRAMES, `应解出 ${FRAMES} 帧：${probe.nb_read_frames}`);
  const md5 = (file) => execFileSync('ffmpeg', ['-v', 'error', '-i', file, '-f', 'framemd5', '-'], { encoding: 'utf8' })
    .split('\n').filter((line) => line && !line.startsWith('#')).map((line) => line.split(',').pop().trim());
  const original = md5(clip), muxed = md5(mp4);
  check(original.length === FRAMES && muxed.length === FRAMES, `两边都应有 ${FRAMES} 帧的 MD5`);
  check(original.every((value, index) => value === muxed[index]), '复用后逐帧解码结果应与原始基本流完全一致');
  return `ffprobe: avc1 ${probe.width}x${probe.height} ${probe.nb_read_frames} 帧；逐帧解码 MD5 与原始码流一致`;
}

/** 触控：归一化坐标要落在**画面内容**上（去掉黑边），MSE 与 WebCodecs 两种元素都要对。 */
async function exerciseTouch(page, server) {
  const waitTouches = (count, what) => waitUntil(() => server.touches.length >= count, what, 5000);
  let base = server.touches.length;

  // 1) 画面正中点一下 → (0.5, 0.5) 按下 + 抬起。
  const center = at(0.5, 0.5);
  await page.mouse('mousePressed', center.x, center.y, 1);
  await page.mouse('mouseReleased', center.x, center.y, 0);
  await waitTouches(base + 2, '点击产生按下+抬起');
  const [down, up] = server.touches.slice(base);
  check(down.phase === 'began' && near(down.x, 0.5) && near(down.y, 0.5), `正中点击应为 (0.5,0.5)：${JSON.stringify(down)}`);
  check(up.phase === 'ended', `随后应抬起：${JSON.stringify(up)}`);

  // 2) 点在左侧黑边上 → 不算触摸。
  base = server.touches.length;
  await page.mouse('mousePressed', CONTENT.l / 2, VIEW.h / 2, 1);
  await page.mouse('mouseReleased', CONTENT.l / 2, VIEW.h / 2, 0);
  await sleep(300);
  check(server.touches.length === base, `黑边上的点击不应产生触控：${JSON.stringify(server.touches.slice(base))}`);

  // 3) 从 (0.25,0.75) 按下拖到右侧黑边 → 贴边到 x=1，再抬起。
  const start = at(0.25, 0.75);
  await page.mouse('mousePressed', start.x, start.y, 1);
  await page.mouse('mouseMoved', VIEW.w - 5, start.y, 1);
  await page.mouse('mouseReleased', VIEW.w - 5, start.y, 0);
  await waitTouches(base + 3, '拖动产生按下+移动+抬起');
  const drag = server.touches.slice(base);
  check(drag[0].phase === 'began' && near(drag[0].x, 0.25) && near(drag[0].y, 0.75), `拖动起点应为 (0.25,0.75)：${JSON.stringify(drag[0])}`);
  const lastMove = drag.filter((event) => event.phase === 'moved').pop();
  check(lastMove && near(lastMove.x, 1) && near(lastMove.y, 0.75), `滑出画面应贴边到 x=1：${JSON.stringify(lastMove)}`);
  check(drag[drag.length - 1].phase === 'ended', '拖动结束应抬起');

  // 4) 两指同时按下 → 两个不同 id 的按下，各自落点正确。
  base = server.touches.length;
  const a = at(0.2, 0.3), b = at(0.8, 0.6);
  await page.touch('touchStart', [{ ...a, id: 0 }, { ...b, id: 1 }]);
  await waitTouches(base + 2, '两指按下');
  await page.touch('touchEnd', []);
  await waitTouches(base + 4, '两指抬起');
  const fingers = server.touches.slice(base).filter((event) => event.phase === 'began');
  check(fingers.length === 2 && fingers[0].id !== fingers[1].id, `应有两个不同 id 的按下：${JSON.stringify(fingers)}`);
  const sorted = fingers.slice().sort((p, q) => p.x - q.x);
  check(near(sorted[0].x, 0.2) && near(sorted[0].y, 0.3) && near(sorted[1].x, 0.8) && near(sorted[1].y, 0.6),
    `两指落点应为 (0.2,0.3) 与 (0.8,0.6)：${JSON.stringify(sorted)}`);

  // 5) 两指张开再并拢（缩放的手势）：两根手指各自的移动都要送到，中途谁也不能被浏览器收走。
  //    浏览器把两指当成「缩放网页」的话，会在手势一开始就给页面发取消——页面随即报抬起，手机上就没有缩放。
  base = server.touches.length;
  const steps = [[0.4, 0.6], [0.35, 0.65], [0.3, 0.7], [0.25, 0.75], [0.2, 0.8], [0.3, 0.7], [0.45, 0.55]];
  const pair = ([left, right]) => [{ ...at(left, 0.5), id: 0 }, { ...at(right, 0.5), id: 1 }];
  await page.touch('touchStart', pair(steps[0]));
  await waitTouches(base + 2, '缩放：两指按下');
  for (const step of steps.slice(1)) {
    await page.touch('touchMove', pair(step));
    await sleep(40);
  }
  const lastOf = (events, id) => events.filter((event) => event.id === id && event.phase === 'moved').pop();
  const pressed = server.touches.slice(base).filter((event) => event.phase === 'began').sort((p, q) => p.x - q.x);
  check(pressed.length === 2, `缩放：应有两个按下：${JSON.stringify(pressed)}`);
  const [leftID, rightID] = [pressed[0].id, pressed[1].id];
  await waitUntil(() => {
    const events = server.touches.slice(base);
    const [left, right] = [lastOf(events, leftID), lastOf(events, rightID)];
    return left && right && near(left.x, 0.45) && near(right.x, 0.55);
  }, '缩放：两指最后的位置都送到了', 5000);
  const during = server.touches.slice(base);
  check(!during.some((event) => event.phase === 'ended' || event.phase === 'cancelled'),
    `缩放：手指还按着，中途不应有抬起或取消：${JSON.stringify(during.filter((event) => event.phase !== 'moved'))}`);
  const reach = (id) => during.filter((event) => event.id === id && event.phase === 'moved').map((event) => event.x);
  const [leftmost, rightmost] = [Math.min(...reach(leftID)), Math.max(...reach(rightID))];
  check(near(leftmost, 0.2) && near(rightmost, 0.8), `缩放：张到最开时两指应在 0.2 与 0.8：${leftmost}、${rightmost}`);
  check(during.filter((event) => event.phase === 'moved').every((event) => near(event.y, 0.5)), '缩放：两指一直在同一条水平线上');
  const before = server.touches.length;
  await page.touch('touchEnd', []);
  await waitTouches(before + 2, '缩放：两指抬起');
  check(server.touches.slice(before).every((event) => event.phase === 'ended'), '缩放：收尾是两个抬起');

  // 6) 两指按着的时候触摸被系统收走（取消）：按着的两根都得抬起，不能留在手机那头一直按着。
  base = server.touches.length;
  await page.touch('touchStart', pair(steps[0]));
  await waitTouches(base + 2, '取消：两指按下');
  await page.touch('touchCancel', []);
  await waitTouches(base + 4, '取消：两指抬起');
  const cancelled = server.touches.slice(base);
  check(cancelled.slice(0, 2).every((event) => event.phase === 'began') && cancelled.slice(2).every((event) => event.phase === 'ended') && cancelled.length === 4,
    `取消：应是两个按下、两个抬起：${JSON.stringify(cancelled)}`);

  // 7) 一根手指点一下（触摸，不是鼠标）：一个按下、一个抬起，没有第二份——浏览器在触摸之后会补一组鼠标事件，
  //    页面得拦住，不然同一下点两次。
  base = server.touches.length;
  const tap = at(0.3, 0.6);
  await page.touch('touchStart', [{ ...tap, id: 0 }]);
  await page.touch('touchEnd', []);
  await waitTouches(base + 2, '触摸点一下');
  await sleep(400);
  const tapped = server.touches.slice(base);
  check(tapped.length === 2 && tapped[0].phase === 'began' && near(tapped[0].x, 0.3) && near(tapped[0].y, 0.6) && tapped[1].phase === 'ended',
    `触摸点一下：只应有一个按下、一个抬起：${JSON.stringify(tapped)}`);

  // 8) 鼠标右键：不算触摸。
  base = server.touches.length;
  await page.mouse('mousePressed', center.x, center.y, 2, 'right');
  await page.mouse('mouseReleased', center.x, center.y, 0, 'right');
  await sleep(300);
  check(server.touches.length === base, `右键不应产生触控：${JSON.stringify(server.touches.slice(base))}`);

  // 9) 按着的时候窗口失了焦点（切到别的窗口）：手指抬起；之后松开鼠标不再多出一份。
  base = server.touches.length;
  await page.mouse('mousePressed', center.x, center.y, 1);
  await waitTouches(base + 1, '失焦：先按下');
  await page.eval("window.dispatchEvent(new Event('blur')), true");
  await waitTouches(base + 2, '失焦：按着的手指抬起');
  await page.mouse('mouseReleased', center.x, center.y, 0);
  await sleep(300);
  const blurred = server.touches.slice(base);
  check(blurred.length === 2 && blurred[0].phase === 'began' && blurred[1].phase === 'ended', `失焦：只应有一个按下、一个抬起：${JSON.stringify(blurred)}`);
  return '点击/黑边/拖动贴边/两指/两指缩放/取消/触摸点一下/右键/失焦 落点全对';
}

/**
 * 滚轮和触控板：没有触摸屏的电脑上，页面拿它们合成手指。带 Ctrl 的滚轮（触控板两指捏合，浏览器报成这样）是
 * 两根手指以光标为中心张开 / 并拢；不带的是一根手指反着拖。停 160 毫秒抬起。
 * 滚轮事件一格接一格发、中间不歇：歇过 160 毫秒页面就当这一下做完了。
 *
 * 每一步都核一条规矩：合成的手指从按下到抬起之间一定动过一段——按下就抬、按下没怎么动就抬，手机上是一次点击，
 * 点中的是光标底下的按钮（头一版在画面边上就是这样）。
 */
async function exerciseWheel(page, server) {
  const since = (base) => server.touches.slice(base);
  const count = (events, phase) => events.filter((event) => event.phase === phase).length;
  const lastMove = (events, id) => events.filter((event) => event.id === id && event.phase === 'moved').pop();
  const lifted = (base, fingers, what) => waitUntil(() => count(since(base), 'ended') >= fingers, what, 5000);
  // 照事件一条条数：同时按着的不超过两根，抬起的都是按着的，最后一根不剩。
  const tidy = (events) => {
    let down = 0;
    for (const event of events) {
      if (event.phase === 'began') down += 1;
      else if (event.phase === 'ended' || event.phase === 'cancelled') down -= 1;
      if (down > 2 || down < 0) return false;
    }
    return down === 0;
  };
  // 没怎么动过就抬起的手指（离按下的地方最远没到过画面的 2.5%）：手机上那是一次点击。
  const taps = (events) => {
    const down = new Map(), found = [];
    for (const event of events) {
      if (event.phase === 'began') down.set(event.id, { x: event.x, y: event.y, far: 0 });
      else if (event.phase === 'moved' && down.has(event.id)) {
        const finger = down.get(event.id);
        finger.far = Math.max(finger.far, Math.hypot(event.x - finger.x, event.y - finger.y));
      } else if (event.phase === 'ended' || event.phase === 'cancelled') {
        const finger = down.get(event.id);
        if (finger && finger.far < 0.025) found.push({ id: event.id, x: finger.x, y: finger.y, far: finger.far });
        down.delete(event.id);
      }
    }
    return found;
  };
  const moving = (events, what) => check(tidy(events) && taps(events).length === 0,
    `${what}：按下抬起要成对，而且每根手指都动过才抬起：没动就抬的 ${JSON.stringify(taps(events))}；${JSON.stringify(events.filter((event) => event.phase !== 'moved'))}`);
  const quiet = async (base, what) => { await sleep(400); check(server.touches.length === base, `${what}：不应产生触控：${JSON.stringify(since(base))}`); };
  const center = at(0.5, 0.5);
  // 页面里的几个数：张开从半距 0.10 起手、并拢从 0.30 起手（也是最远），最近 0.06；滚轮一格的量乘 0.008 取指数；
  // 合成的手指够得到的范围是画面四边各往里收 2%。
  const OPEN = 0.10, WIDE = 0.30, STEP = 0.008, EDGE = 0.02;
  const pinchAt = async (point, deltaY, times) => { for (let i = 0; i < times; i++) await page.wheel(point.x, point.y, 0, deltaY, true); };
  const pressedPair = (events) => events.filter((event) => event.phase === 'began').sort((p, q) => p.x - q.x);
  const pairAt = (events, pressed, middle, half) => {
    const [left, right] = [lastMove(events, pressed[0].id), lastMove(events, pressed[1].id)];
    return left && right && near(left.x, middle - half) && near(right.x, middle + half);
  };

  // 1) 量不够不按下：带 Ctrl 滚一小格（27%，不到三成）、不带 Ctrl 滚 5 个像素（不到画面短边的 5%）、带 Ctrl 横着滚
  //    （缩放的量是零）——都只攒着，停下之后清掉，一根手指都不按。
  let base = server.touches.length;
  await pinchAt(center, -30, 1);
  await quiet(base, '缩放的量不够');
  await page.wheel(center.x, center.y, 0, 5);
  await quiet(base, '拖的量不够');
  await page.wheel(center.x, center.y, 30, 0, true);
  await quiet(base, '带 Ctrl 横着滚');
  // 两样交替着来，各攒各的、不串：拖 8 个像素、缩放一小格、再拖 8 个像素——拖的两回没攒到一起（8 + 8 就够按下了）。
  await page.wheel(center.x, center.y, 0, 8);
  await pinchAt(center, -10, 1);
  await page.wheel(center.x, center.y, 0, 8);
  await quiet(base, '拖、缩放、拖交替着来');
  // 反过来也一样：缩放 17%、拖 3 个像素、再缩放 17%——缩放的两回没攒到一起（乘起来就过三成了）。
  await pinchAt(center, -20, 1);
  await page.wheel(center.x, center.y, 0, 3);
  await pinchAt(center, -20, 1);
  await quiet(base, '缩放、拖、缩放交替着来');

  // 2) 张开四格：第二格攒够了才按下——两指在光标左右各 0.10 处，按下的同时把攒的两格走完；停下之后抬起。
  //    当中夹一格量是零的（带 Ctrl 横着滚）：手指不抬，接着张。
  base = server.touches.length;
  await pinchAt(center, -30, 3);
  await page.wheel(center.x, center.y, 30, 0, true);
  await pinchAt(center, -30, 1);
  await lifted(base, 2, '滚轮缩放：停下之后两指抬起');
  let events = since(base);
  let pressed = pressedPair(events);
  check(pressed.length === 2 && near(pressed[0].x, 0.5 - OPEN) && near(pressed[1].x, 0.5 + OPEN)
    && near(pressed[0].y, 0.5) && near(pressed[1].y, 0.5), `滚轮缩放：两指应在光标左右各 ${OPEN} 处按下：${JSON.stringify(pressed)}`);
  let half = OPEN * Math.exp(4 * 30 * STEP);
  check(pairAt(events, pressed, 0.5, half), `滚轮缩放：张开四格后两指应在 ${(0.5 - half).toFixed(3)} 与 ${(0.5 + half).toFixed(3)}：${JSON.stringify(events.slice(-4))}`);
  check(count(events, 'began') === 2 && count(events, 'ended') === 2, `滚轮缩放：一次按下、一次抬起：${JSON.stringify(events)}`);
  check(events.filter((event) => event.phase === 'moved').every((event) => near(event.y, 0.5)), '滚轮缩放：两指一直在光标那条水平线上');
  moving(events, '滚轮缩放');

  // 3) 并拢三格：一格就够了，两指从左右各 0.30 处按下，越并越近。
  base = server.touches.length;
  await pinchAt(center, 40, 3);
  await lifted(base, 2, '滚轮并拢：停下之后两指抬起');
  events = since(base);
  pressed = pressedPair(events);
  half = WIDE * Math.exp(-3 * 40 * STEP);
  check(pressed.length === 2 && near(pressed[0].x, 0.5 - WIDE) && near(pressed[1].x, 0.5 + WIDE) && pairAt(events, pressed, 0.5, half),
    `滚轮并拢：应从左右各 ${WIDE} 处按下，三格后到 ${(0.5 - half).toFixed(3)} 与 ${(0.5 + half).toFixed(3)}：${JSON.stringify(events.slice(-4))}`);
  moving(events, '滚轮并拢');

  // 4) 一直张八格：第四格张到头（0.30），停在头上；第五格抬起、当场重新起手；第八格又到头。两次按下、两次抬起。
  base = server.touches.length;
  await pinchAt(center, -40, 8);
  await lifted(base, 4, '滚轮一直张：抬起两回');
  events = since(base);
  check(count(events, 'began') === 4 && count(events, 'ended') === 4, `滚轮一直张：应是两次起手：${JSON.stringify(events.filter((event) => event.phase !== 'moved'))}`);
  const widest = Math.max(...events.map((event) => Math.abs(event.x - 0.5)));
  check(near(widest, WIDE), `滚轮一直张：最远应张到 ${WIDE} 停住：${widest}`);
  check(events.filter((event) => event.phase === 'began').every((event) => near(Math.abs(event.x - 0.5), OPEN)), '滚轮一直张：两次都从 0.10 起手');
  moving(events, '滚轮一直张');

  //    一直并八格也一样：第六格并到头（0.06），停在头上；第七格抬起、当场从 0.30 重新起手。
  base = server.touches.length;
  await pinchAt(center, 40, 8);
  await lifted(base, 4, '滚轮一直并：抬起两回');
  events = since(base);
  check(count(events, 'began') === 4 && count(events, 'ended') === 4, `滚轮一直并：应是两次起手：${JSON.stringify(events.filter((event) => event.phase !== 'moved'))}`);
  const narrowest = Math.min(...events.map((event) => Math.abs(event.x - 0.5)));
  check(near(narrowest, 0.06), `滚轮一直并：最近应并到 0.06 停住：${narrowest}`);
  check(events.filter((event) => event.phase === 'began').every((event) => near(Math.abs(event.x - 0.5), WIDE)), '滚轮一直并：两次都从 0.30 起手');
  moving(events, '滚轮一直并');

  // 5) 不带 Ctrl 往下滚三格：一根手指从光标处按下，一格往上拖 30 个像素；停下之后抬起。
  base = server.touches.length;
  for (let i = 0; i < 3; i++) await page.wheel(center.x, center.y, 0, 30);
  await lifted(base, 1, '滚轮拖动：停下之后抬起');
  events = since(base);
  check(count(events, 'began') === 1 && near(events[0].x, 0.5) && near(events[0].y, 0.5), `滚轮拖动：应从光标处按下一根：${JSON.stringify(events)}`);
  let dragged = lastMove(events, events[0].id);
  check(dragged && near(dragged.x, 0.5) && near(dragged.y, 0.5 - 90 / H), `滚轮拖动：往下滚 90 像素，手指应往上到 ${(0.5 - 90 / H).toFixed(3)}：${JSON.stringify(dragged)}`);
  moving(events, '滚轮拖动');

  // 6) 往右滚两格：手指往左拖。
  base = server.touches.length;
  for (let i = 0; i < 2; i++) await page.wheel(center.x, center.y, 40, 0);
  await lifted(base, 1, '滚轮横拖：停下之后抬起');
  events = since(base);
  dragged = lastMove(events, events[0].id);
  check(dragged && near(dragged.x, 0.5 - 80 / W) && near(dragged.y, 0.5), `滚轮横拖：应到 ${(0.5 - 80 / W).toFixed(3)}：${JSON.stringify(dragged)}`);
  moving(events, '滚轮横拖');

  // 7) 一点一点滚（触控板）：5 个像素一格，第三格攒够了才按下，按下的同时把 15 个像素走完。
  base = server.touches.length;
  for (let i = 0; i < 3; i++) await page.wheel(center.x, center.y, 0, 5);
  await lifted(base, 1, '一点一点滚：停下之后抬起');
  events = since(base);
  dragged = lastMove(events, events[0].id);
  check(count(events, 'began') === 1 && near(events[0].y, 0.5) && dragged && near(dragged.y, 0.5 - 15 / H), `一点一点滚：应从光标处按下、到 ${(0.5 - 15 / H).toFixed(3)}：${JSON.stringify(events)}`);
  moving(events, '一点一点滚');

  // 8) 拖到头：一格 100 个像素，第二格就出了范围——抬起，当场从光标处重新按下接着拖。三格三次按下。
  base = server.touches.length;
  for (let i = 0; i < 3; i++) await page.wheel(center.x, center.y, 0, 100);
  await lifted(base, 3, '滚轮拖到头：抬起三回');
  events = since(base);
  check(count(events, 'began') === 3 && events.filter((event) => event.phase === 'began').every((event) => near(event.y, 0.5)),
    `滚轮拖到头：每回都从光标处重新按下：${JSON.stringify(events.filter((event) => event.phase !== 'moved'))}`);
  moving(events, '滚轮拖到头');

  // 9) 光标贴着顶边（离边 30 个像素）往下滚一格 100 个像素：手指要往上走 100，光标处走不开——按下的地方往下让到
  //    走得完，一路拖到顶边里面一点。不许按下就抬（那是点了光标底下的按钮）。
  base = server.touches.length;
  const top = at(0.5, 30 / H);
  await page.wheel(top.x, top.y, 0, 100);
  await lifted(base, 1, '贴着顶边滚：停下之后抬起');
  events = since(base);
  dragged = lastMove(events, events[0].id);
  check(count(events, 'began') === 1 && near(events[0].y, EDGE + 100 / H) && dragged && near(dragged.y, EDGE),
    `贴着顶边滚：应从 ${(EDGE + 100 / H).toFixed(3)} 按下、拖到 ${EDGE}：${JSON.stringify(events)}`);
  moving(events, '贴着顶边滚');

  // 10) 光标贴着左边（离边 20 个像素）往右滚一格 100 个像素：同样往里让。
  base = server.touches.length;
  const leftEdge = at(20 / W, 0.5);
  await page.wheel(leftEdge.x, leftEdge.y, 100, 0);
  await lifted(base, 1, '贴着左边滚：停下之后抬起');
  events = since(base);
  dragged = lastMove(events, events[0].id);
  check(count(events, 'began') === 1 && near(events[0].x, EDGE + 100 / W) && dragged && near(dragged.x, EDGE),
    `贴着左边滚：应从 ${(EDGE + 100 / W).toFixed(3)} 按下、拖到 ${EDGE}：${JSON.stringify(events)}`);
  moving(events, '贴着左边滚');

  // 11) 光标在画面最左边一成处放大两格：贴着边两根手指摆不开，中心往里让到离边三成宽（0.32），照样张得开。
  base = server.touches.length;
  await pinchAt(at(0.1, 0.5), -40, 2);
  await lifted(base, 2, '贴着左边放大：停下之后两指抬起');
  events = since(base);
  pressed = pressedPair(events);
  const middle = EDGE + WIDE;
  half = OPEN * Math.exp(2 * 40 * STEP);
  check(pressed.length === 2 && near(pressed[0].x, middle - OPEN) && near(pressed[1].x, middle + OPEN) && pairAt(events, pressed, middle, half),
    `贴着左边放大：应以 ${middle} 为中心、从 ${OPEN} 张到 ${half.toFixed(3)}：${JSON.stringify(events)}`);
  moving(events, '贴着左边放大');

  // 12) 光标在黑边上：滚轮、带 Ctrl 的滚轮都不算。
  base = server.touches.length;
  await page.wheel(CONTENT.l / 2, VIEW.h / 2, 0, 100);
  await page.wheel(CONTENT.l / 2, VIEW.h / 2, 0, -40, true);
  await quiet(base, '黑边上的滚轮');

  // 13) 鼠标键按着的时候滚：不合成手指。
  base = server.touches.length;
  await page.mouse('mousePressed', center.x, center.y, 1);
  await page.wheel(center.x, center.y, 0, -40, true);
  await page.wheel(center.x, center.y, 0, 100);
  await sleep(300);
  await page.mouse('mouseReleased', center.x, center.y, 0);
  await lifted(base, 1, '按着鼠标滚：松开鼠标后抬起');
  events = since(base);
  check(events.length === 2 && events[0].phase === 'began' && events[1].phase === 'ended', `按着鼠标滚：只应有鼠标自己的按下和抬起：${JSON.stringify(events)}`);

  // 14) 滚到一半按下鼠标：合成的两指先抬起（它们动过了），再是鼠标的按下。
  base = server.touches.length;
  await page.wheel(center.x, center.y, 0, -40, true);
  const press = at(0.5, 0.3);
  await page.mouse('mousePressed', press.x, press.y, 1);
  await page.mouse('mouseReleased', press.x, press.y, 0);
  await lifted(base, 3, '滚到一半按鼠标：三次抬起');
  events = since(base);
  const phases = events.filter((event) => event.phase !== 'moved').map((event) => event.phase).join(',');
  check(phases === 'began,began,ended,ended,began,ended' && tidy(events), `滚到一半按鼠标：合成的先抬起：${phases}`);
  const secondLift = events.map((event, index) => (event.phase === 'ended' ? index : -1)).filter((index) => index >= 0)[1];
  moving(events.slice(0, secondLift + 1), '滚到一半按鼠标（合成的那两根）');
  const clicked = events.filter((event) => event.phase === 'began').pop();
  check(near(clicked.x, 0.5) && near(clicked.y, 0.3), `滚到一半按鼠标：鼠标落点应为 (0.5,0.3)：${JSON.stringify(clicked)}`);

  // 15) Safari 的触控板捏合报的是 gesture 那一组事件（Chrome 自己不发，这里照样子发给页面）：放大到两倍，停下抬起；
  //     再来一次放大到一倍半——倍数是相对各自起手那一刻的，第二次不接着第一次的算。
  const gesture = (scales) => page.eval(`(function(){
    var stage = document.getElementById('stage');
    function fire(type, scale){
      var e = new Event(type, { bubbles: true, cancelable: true });
      e.scale = scale; e.clientX = ${center.x}; e.clientY = ${center.y};
      stage.dispatchEvent(e);
    }
    var scales = ${JSON.stringify(scales)}, i;
    fire('gesturestart', 1);
    for (i = 0; i < scales.length; i++) fire('gesturechange', scales[i]);
    fire('gestureend', scales[scales.length - 1]);
    return true;
  })()`);
  for (const [scales, what] of [[[1.5, 2], '放大到两倍'], [[1.5], '第二次放大到一倍半']]) {
    base = server.touches.length;
    await gesture(scales);
    await lifted(base, 2, `捏合事件（${what}）：停下之后两指抬起`);
    events = since(base);
    pressed = pressedPair(events);
    half = OPEN * scales[scales.length - 1];
    check(pressed.length === 2 && near(pressed[0].x, 0.5 - OPEN) && near(pressed[1].x, 0.5 + OPEN) && pairAt(events, pressed, 0.5, half),
      `捏合事件（${what}）：两指应从 ${OPEN} 起手、到 ${(0.5 - half).toFixed(2)} 与 ${(0.5 + half).toFixed(2)}：${JSON.stringify(events.slice(-4))}`);
    moving(events, `捏合事件（${what}）`);
  }
  return '滚轮：量不够不按/缩放/并拢/到头再起手/拖/一点一点滚/拖到头/贴边往里让/黑边/真手指优先/捏合事件 全对，没有一根手指按下没动就抬';
}

/** 在给定的几何下点几下，核对落点：正中、靠角、黑边上（不算触摸）、两指。 */
async function tapsLandWhereExpected(page, server, g, what) {
  const waitTouches = (count, why) => waitUntil(() => server.touches.length >= count, `${what}：${why}`, 5000);
  const tap = async (nx, ny) => {
    const base = server.touches.length, point = g.at(nx, ny);
    await page.mouse('mousePressed', point.x, point.y, 1);
    await page.mouse('mouseReleased', point.x, point.y, 0);
    await waitTouches(base + 2, `点 (${nx},${ny}) 产生按下+抬起`);
    const [down, up] = server.touches.slice(base);
    check(down.phase === 'began' && near(down.x, nx) && near(down.y, ny), `${what}：点 (${nx},${ny}) 落在了 ${JSON.stringify(down)}`);
    check(up.phase === 'ended', `${what}：随后应抬起：${JSON.stringify(up)}`);
  };
  await tap(0.5, 0.5);
  await tap(0.1, 0.9);
  await tap(0.95, 0.05);

  // 黑边上点一下不算触摸（画面正好铺满窗口时没有黑边，跳过）。
  const bar = g.content.l > 4 ? { x: g.content.l / 2, y: g.view.h / 2 }
    : g.content.t > 4 ? { x: g.view.w / 2, y: g.content.t / 2 } : null;
  if (bar) {
    const base = server.touches.length;
    await page.mouse('mousePressed', bar.x, bar.y, 1);
    await page.mouse('mouseReleased', bar.x, bar.y, 0);
    await sleep(250);
    check(server.touches.length === base, `${what}：黑边上的点击不应产生触控：${JSON.stringify(server.touches.slice(base))}`);
  }

  const base = server.touches.length;
  const a = g.at(0.2, 0.3), b = g.at(0.8, 0.6);
  await page.touch('touchStart', [{ ...a, id: 0 }, { ...b, id: 1 }]);
  await waitTouches(base + 2, '两指按下');
  await page.touch('touchEnd', []);
  await waitTouches(base + 4, '两指抬起');
  const fingers = server.touches.slice(base).filter((event) => event.phase === 'began').sort((p, q) => p.x - q.x);
  check(fingers.length === 2 && near(fingers[0].x, 0.2) && near(fingers[0].y, 0.3) && near(fingers[1].x, 0.8) && near(fingers[1].y, 0.6),
    `${what}：两指落点应为 (0.2,0.3) 与 (0.8,0.6)：${JSON.stringify(fingers)}`);
}

/**
 * 窗口大小变化（车机上拉动分屏、横竖屏切换、换一块屏）：窗口放得下画面就照原始大小居中（不拉大），放不下才
 * 等比缩小；触控落点仍然准。画面画在哪一块用截图核对，不信页面自己报的数。编码尺寸此时不变（没开「编码尺寸
 * 跟着窗口走」），用例里钉住。
 */
async function windowResize({ bin, chrome }, { name, query, expectDecoder }) {
  const MW = 320, MH = 240;
  const clip = join(work, 'markers.h264');
  makeMarkerClip(clip, MW, MH);
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  // 视口（CSS 像素）与设备像素比：起始大小、宽屏车机半屏那么宽、一半宽、竖屏、正好铺满、放不下（等比缩小）、
  // 竖着也放不下、高分屏、再拉回宽屏。
  const sizes = [
    [1280, 800, 1], [1908, 672, 1], [954, 672, 1], [600, 900, 1], [MW, MH, 1], [240, 200, 1], [200, 400, 1], [1280, 800, 2],
    [1908, 672, 1],
  ];
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 10', { timeout: 20000, what: '出画面' });
    const connectsBefore = (await stats(page)).connects;
    const lines = [];
    for (const [w, h, ratio] of sizes) {
      const what = `窗口 ${w}x${h}${ratio > 1 ? `（设备像素比 ${ratio}）` : ''}`;
      await page.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: ratio, mobile: false });
      const g = nativeSized({ w, h }, ratio, MW, MH), c = g.content;
      await page.waitFor(`(function(){ var r = window.__castlink.stats().content; return !!r && Math.abs(r.l-${c.l})<0.6 && ` +
        `Math.abs(r.t-${c.t})<0.6 && Math.abs(r.w-${c.w})<0.6 && Math.abs(r.h-${c.h})<0.6; })()`,
        { timeout: 5000, what: `${what}：页面算出的内容区应为 ${JSON.stringify(c)}` });
      const shownBefore = (await stats(page)).framesShown;
      await page.waitFor(`window.__castlink.stats().framesShown >= ${shownBefore + 3}`, { timeout: 5000, what: `${what}：改完大小后画面还在走` });

      // 截图核对：亮的像素正好占满内容区；四角的标记各在其位。
      const image = readPixels(await page.screenshot(join(out, `${name}-${w}x${h}@${ratio}.png`)));
      check(image.width === w * ratio && image.height === h * ratio, `${what}：截图应为 ${w * ratio}x${h * ratio}，实际 ${image.width}x${image.height}`);
      const box = brightBox(image), slack = 2 * ratio;
      const expected = { l: c.l * ratio, t: c.t * ratio, r: (c.l + c.w) * ratio, b: (c.t + c.h) * ratio };
      for (const edge of ['l', 't', 'r', 'b']) {
        check(Math.abs(box[edge] - expected[edge]) <= slack,
          `${what}：画面应画在 ${JSON.stringify(expected)}，截图里是 ${JSON.stringify(box)}`);
      }
      const full = (luma) => (luma - 16) * 255 / 219;  // 码流里的亮度 → 屏幕上的灰度
      const spot = (nx, ny) => { const p = g.at(nx, ny); return image.red(p.x * ratio, p.y * ratio); };
      const marks = { topLeft: spot(0.06, 0.06), topRight: spot(0.94, 0.06), bottomLeft: spot(0.06, 0.94), bottomRight: spot(0.94, 0.94), middle: spot(0.5, 0.5) };
      for (const key of Object.keys(marks)) {
        check(Math.abs(marks[key] - full(MARKER_LUMA[key])) <= 12,
          `${what}：${key} 处的灰度应约为 ${full(MARKER_LUMA[key]).toFixed(0)}，实际 ${marks[key]}（${JSON.stringify(marks)}）`);
      }

      await tapsLandWhereExpected(page, server, g, what);
      // 手机这头知道窗口现在多大：页面在窗口停下来 0.3 秒后就报，不等 2 秒一次的例行自报。
      const reported = () => [...server.viewers.values()].some((r) => r.viewW === w && r.viewH === h && r.dpr === ratio);
      try { await waitUntil(reported, `${what}：服务端应收到新的窗口大小`, 1500); }
      catch (error) { throw new CheckFailed(`${error.message}；目前收到的：${JSON.stringify([...server.viewers.values()].map((r) => [r.viewW, r.viewH, r.dpr]))}`); }
      const s = await stats(page);
      check(s.width === MW && s.height === MH, `${what}：编码尺寸现在不随窗口变，应仍是 ${MW}x${MH}，实际 ${s.width}x${s.height}`);
      lines.push(`${w}x${h}${ratio > 1 ? '@' + ratio : ''}→${g.native ? '原样' : '缩小'} ${(c.w * ratio).toFixed(0)}x${(c.h * ratio).toFixed(0)}`);
    }
    const s = await stats(page);
    check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
    check(s.errors.length === 0 && page.exceptions.length === 0, `页面不应报错：${JSON.stringify(s.errors)} ${JSON.stringify(page.exceptions)}`);
    check(s.connects === connectsBefore, `改窗口大小不应重连：${connectsBefore} → ${s.connects}`);
    return `${s.decoder}：${lines.join('，')}；每一档截图里画面都居中（放得下不拉大、放不下等比缩小）、四角标记在位，点击 / 黑边 / 两指落点全对；` +
      `每次改完 1.5 秒内服务端都收到了新的窗口大小；没有重连；编码尺寸始终 ${MW}x${MH}`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 编码尺寸跟着窗口走（`serve --demo --fit-window`）：窗口多大就编多大，不超过 `--size`；窗口的宽或高变了两成
 * 以上、并且停了 1 秒才重新编。现编的演示图样（ffmpeg），走的是产品的同一条管道：页面报窗口大小 → 接收端
 * 定尺寸 → 编排器让画面源按新尺寸重来 → 页面在同一条连接上接着播。
 *
 * 每一步核对三处：服务端报出的格式变化（`format` 事件）、页面解出来的画面尺寸、截图里画面铺在哪。
 */
async function fitWindow({ bin, chrome }, { name, query, expectDecoder }) {
  const CEILING = { w: 1280, h: 720 };
  const server = await startServer(bin, ['--demo', '--size', `${CEILING.w}x${CEILING.h}`, '--fit-window', '--port', '0', '--bind', '127.0.0.1']);
  const page = await chrome.newPage();
  const setWindow = (w, h, ratio = 1) =>
    page.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: ratio, mobile: false });
  const streamIs = (w, h) => `(function(){ var s = window.__castlink && window.__castlink.stats(); return !!s && s.width === ${w} && s.height === ${h}; })()`;
  const lastFormat = () => server.formats[server.formats.length - 1];
  const lines = [];
  try {
    await page.send('Page.addScriptToEvaluateOnNewDocument', { source: PROBE });
    // 第一步：窗口比上限小。打开页面之前就把窗口定好——页面在第一条消息里报窗口大小，手机不等就按它编。
    await setWindow(800, 450);
    await page.goto(`http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor(streamIs(800, 450), { timeout: 20000, what: '第一个观众的窗口是 800x450：画面应当改按 800x450 编' });
    await page.waitFor('window.__castlink.stats().framesShown >= 10', { timeout: 20000, what: '按新尺寸出画面' });
    check(server.formats.length === 1 && lastFormat().width === 800 && lastFormat().height === 450,
      `服务端应当只报一次格式变化（800x450），实际 ${JSON.stringify(server.formats)}`);
    const connects = (await stats(page)).connects;
    lines.push('800x450 的窗口 → 编 800x450（第一次不等）');

    // 核对画面铺满窗口：截图里亮的像素占满整个视口（演示图样没有黑边）。
    const filled = async (w, h, ratio, what) => {
      const image = readPixels(await page.screenshot(join(out, `${name}-${w}x${h}@${ratio}.png`)));
      check(image.width === w * ratio && image.height === h * ratio, `${what}：截图应为 ${w * ratio}x${h * ratio}，实际 ${image.width}x${image.height}`);
      return brightBox(image, 40);
    };
    let box = await filled(800, 450, 1, '800x450');
    check(box.l <= 4 && box.t <= 4 && box.r >= 796 && box.b >= 446, `800x450：画面应当铺满窗口，截图里画面在 ${JSON.stringify(box)}`);

    // 第二步：小变化（宽、高都不到两成）不重新编。
    const formatsBefore = server.formats.length;
    await setWindow(900, 500);
    await waitUntil(() => [...server.viewers.values()].some((r) => r.viewW === 900 && r.viewH === 500), '服务端收到 900x500 的窗口', 3000);
    await sleep(2200);
    check(server.formats.length === formatsBefore, `窗口只变了一成多，不该重新编：${JSON.stringify(server.formats.slice(formatsBefore))}`);
    let s = await stats(page);
    check(s.width === 800 && s.height === 450, `小变化之后画面应仍是 800x450，实际 ${s.width}x${s.height}`);
    lines.push('→900x500（一成多）不改');

    // 第三步：拖着改——每 150 毫秒变一次，一共 6 次，停在 480x270。拖的过程中不改，停下来 1 秒后只改一次。
    // 前四步离 800x450 都不到两成；第五步过了两成，紧接着就是最后一步——页面要是恰好在第五步上例行自报了一次，
    // 接收端开始等它稳定，不到半秒后最后一步的窗口到了，改等新的，仍然只改一次。
    const dragStarted = Date.now(), formatsAtDrag = server.formats.length;
    for (const [w, h] of [[780, 438], [740, 416], [700, 393], [660, 371], [560, 315], [480, 270]]) {
      await setWindow(w, h);
      await sleep(150);
    }
    const dragEnded = Date.now();
    await page.waitFor(streamIs(480, 270), { timeout: 15000, what: '拖到 480x270 停下：画面应当改按 480x270 编' });
    const changes = server.formats.slice(formatsAtDrag);
    check(changes.length === 1 && changes[0].width === 480 && changes[0].height === 270,
      `拖动窗口只该在停下之后改一次（480x270），实际 ${JSON.stringify(changes)}`);
    const settled = changes[0].at - dragEnded;
    // 停下 → 页面 0.3 秒后报 → 再稳定 1 秒。下限留一点余量给事件到这边的先后。
    check(settled >= 700, `应当等窗口停稳了才改，实际停下后 ${settled} 毫秒就改了（拖了 ${dragEnded - dragStarted} 毫秒）`);
    check(settled <= 5000, `窗口停下后迟迟不改：${settled} 毫秒`);
    const shownBefore = (await stats(page)).framesShown;
    await page.waitFor(`window.__castlink.stats().framesShown >= ${shownBefore + 10}`, { timeout: 15000, what: '改成 480x270 之后画面接着走' });
    box = await filled(480, 270, 1, '480x270');
    check(box.l <= 4 && box.t <= 4 && box.r >= 476 && box.b >= 266, `480x270：画面应当铺满窗口，截图里画面在 ${JSON.stringify(box)}`);
    lines.push(`→拖 6 步停在 480x270：停下后 ${(settled / 1000).toFixed(1)} 秒改，只改一次`);

    // 第四步：窗口比上限大（宽屏车机半屏那么宽）：等比缩进 1280x720 的框里。1908x672 → 1280x450。
    await setWindow(1908, 672);
    await page.waitFor(streamIs(1280, 450), { timeout: 15000, what: '窗口 1908x672 超过上限：应当编 1280x450（等比缩进 1280x720）' });
    check(lastFormat().width === 1280 && lastFormat().height === 450, `服务端报的应是 1280x450：${JSON.stringify(lastFormat())}`);
    lines.push('→1908x672（超过上限）→ 编 1280x450');

    // 第五步：高分屏。CSS 像素 400x300、设备像素比 2 → 屏幕像素 800x600。
    await setWindow(400, 300, 2);
    await page.waitFor(streamIs(800, 600), { timeout: 15000, what: '窗口 400x300、设备像素比 2：应当编 800x600' });
    box = await filled(400, 300, 2, '400x300@2');
    check(box.l <= 8 && box.t <= 8 && box.r >= 792 && box.b >= 592, `400x300@2：画面应当铺满窗口，截图里画面在 ${JSON.stringify(box)}`);
    lines.push('→400x300@2 → 编 800x600');

    // 第六步：竖着的窗口。上限不分横竖：450x800 在 720x1280 的框里，照窗口编。
    await setWindow(450, 800);
    await page.waitFor(streamIs(450, 800), { timeout: 15000, what: '竖着的窗口 450x800：应当编 450x800' });
    const shownAtEnd = (await stats(page)).framesShown;
    await page.waitFor(`window.__castlink.stats().framesShown >= ${shownAtEnd + 10}`, { timeout: 15000, what: '改成竖的之后画面接着走' });
    lines.push('→450x800（竖）→ 编 450x800');

    s = await stats(page);
    check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
    check(s.errors.length === 0 && page.exceptions.length === 0, `页面不应报错：${JSON.stringify(s.errors)} ${JSON.stringify(page.exceptions)}`);
    check(s.connects === connects, `改编码尺寸不应重连：${connects} → ${s.connects}`);
    check(server.formats.length === 5, `全程应当改 5 次尺寸，实际 ${server.formats.length} 次：${JSON.stringify(server.formats.map((f) => `${f.width}x${f.height}`))}`);
    return `${s.decoder}：${lines.join('，')}；全程 ${server.formats.length} 次改尺寸、没有重连、页面没有报错`;
  } finally {
    await page.close();
    await server.stop();
  }
}

/**
 * 颜色：浏览器把码流解成屏幕上的 RGB 时用哪套矩阵。
 *
 * 手机把屏幕画面（RGB）转成 YUV 时用的是 BT.601 还是 BT.709，浏览器得用同一套转回来，否则颜色会偏
 * （饱和的红、绿最明显）。码流里写了颜色说明，浏览器照着办；没写，浏览器自己猜。
 * 这里把已知颜色的色条按两种矩阵各编一份，颜色说明写与不写各一份，标清、高清各一份，读回屏幕上的 RGB：
 * - 写了说明的，颜色必须对（断言）；
 * - 没写说明的，把浏览器猜的结果打出来（不断言：那是浏览器的事，换个版本可能就变）。
 */
async function colorMatrix({ bin, chrome }, { query, expectDecoder }) {
  const sizes = [[320, 240, '标清 320x240'], [1280, 720, '高清 1280x720'], [1900, 672, '宽屏半屏 1900x672']];
  // [名字, 转 YUV 用的矩阵, 码流里的颜色说明, 是否断言颜色必须对]
  const variants = [
    ['601 矩阵、不说明', 'bt601', [2, 2, 2], false],
    ['709 矩阵、不说明', 'bt709', [2, 2, 2], false],
    ['601 矩阵、说明 709 原色 + 601 矩阵', 'bt601', [1, 1, 6], true],
    ['709 矩阵、说明 709', 'bt709', [1, 1, 1], true],
  ];
  const lines = [], failures = [];
  // 8 位、有限范围的 YUV 再加一次有损编码，饱和色的单个通道本来就会差出十来级（实测最多 12）；
  // 矩阵用错的话差的是三四十级（实测 30–44），两者分得开。
  const TOLERANCE = 16;
  for (const [w, h, sizeName] of sizes) {
    for (const [variantName, matrix, tags, mustMatch] of variants) {
      const clip = join(work, `bars-${w}x${h}-${matrix}-${tags.join('')}.h264`);
      makeColorBars(clip, w, h, matrix, tags);
      const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
      let page;
      try {
        page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
        await page.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 8', { timeout: 20000, what: `${sizeName} ${variantName}：出画面` });
        const s = await stats(page);
        check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
        check(s.width === w && s.height === h, `画面应为 ${w}x${h}，实际 ${s.width}x${s.height}`);
        const shown = await page.eval(`(function(n){
          var s = window.__castlink.stats(), el = document.getElementById(s.decoder === 'mse' ? 'mv' : 'v');
          var c = document.createElement('canvas'); c.width = s.width; c.height = s.height;
          var g = c.getContext('2d'); g.drawImage(el, 0, 0, s.width, s.height);
          var out = [];
          for (var i = 0; i < n; i++) { var d = g.getImageData(Math.floor((i + 0.5) * s.width / n), Math.floor(s.height / 2), 1, 1).data; out.push([d[0], d[1], d[2]]); }
          return out; })(${COLOR_BARS.length})`);
        const errors = shown.map((rgb, i) => Math.max(...rgb.map((v, k) => Math.abs(v - COLOR_BARS[i][k]))));
        const worst = Math.max(...errors), at = errors.indexOf(worst);
        if (mustMatch && worst > TOLERANCE) {
          failures.push(`${sizeName} ${variantName}：颜色应当对（各通道差 ≤ ${TOLERANCE}），最差的一条是 ${JSON.stringify(COLOR_BARS[at])} → ${JSON.stringify(shown[at])}`);
        }
        lines.push(`${sizeName}，${variantName}：最大偏差 ${worst}${worst > TOLERANCE ? `（${JSON.stringify(COLOR_BARS[at])} 显示成 ${JSON.stringify(shown[at])}）` : ''}`);
      } finally {
        if (page) await page.close();
        await server.stop();
      }
    }
  }
  const report = `${expectDecoder}：\n      ` + lines.join('\n      ');
  check(failures.length === 0, failures.join('；') + '\n      ' + report);
  return report;
}

/**
 * 真编码器编出来的码流在浏览器里颜色对不对。
 *
 * 上一条用的是 x264 现编的色条；这一条用手机的硬件编码器（VideoToolbox）经产品的编码器适配器出来的码流——
 * 参数集里的颜色说明是产品自己补上去的，要确认的正是「补上去的这一段浏览器认」。这些码流在 Mac 上编出来，
 * 不在仓库里：用 `--streams-dir <目录>` 或环境变量 CASTLINK_VT_STREAMS 指给它；没给、或者目录不存在，这条就跳过。
 *
 * 画面是固定的校准图样（1904x672）：六条竖色条在 x=[96,1808)，四角各一个 96x96 的色块，底色 (16,16,16)。
 * 码流里写了颜色说明的，颜色必须对（断言）；没写的只把浏览器猜的结果打出来。
 */
const CALIBRATION = {
  width: 1904, height: 672,
  points: [
    ...[[240, 240, 240], [240, 240, 0], [0, 240, 240], [0, 240, 0], [240, 0, 240], [240, 0, 0]]
      .map((color, i) => ({ x: Math.floor(96 + (i + 0.5) * (1808 - 96) / 6), y: 336, color })),
    { x: 48, y: 48, color: [255, 0, 0] }, { x: 1856, y: 48, color: [0, 255, 0] },
    { x: 48, y: 624, color: [0, 0, 255] }, { x: 1856, y: 624, color: [255, 255, 0] },
    { x: 952, y: 80, color: [16, 16, 16] },
  ],
};
async function colorStreams({ bin, chrome }, { query, expectDecoder }) {
  const dir = option('--streams-dir') || process.env.CASTLINK_VT_STREAMS || '';
  if (!dir) return { skipped: '没有真编码器的码流（用 --streams-dir 或环境变量 CASTLINK_VT_STREAMS 指定目录）' };
  if (!existsSync(dir)) return { skipped: `没有真编码器的码流（${dir} 不存在；用 --streams-dir 指定）` };
  const files = readdirSync(dir).filter((name) => name.endsWith('.h264')).sort();
  if (!files.length) return { skipped: `${dir} 里没有 .h264 文件` };
  const TOLERANCE = 16;
  const lines = [], failures = [];
  for (const file of files) {
    const path = join(dir, file);
    const probe = execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries',
      'stream=width,height,color_space,color_range', '-of', 'csv=p=0', path], { encoding: 'utf8' }).trim().split(',');
    const [width, height, colorRange, colorSpace] = [Number(probe[0]), Number(probe[1]), probe[2], probe[3]];
    if (width !== CALIBRATION.width || height !== CALIBRATION.height) {
      lines.push(`${file}：${width}x${height}，不是校准图样的尺寸，没有看`);
      continue;
    }
    const declared = colorSpace && colorSpace !== 'unknown';
    const server = await startServer(bin, ['--h264', path, '--loop', '--port', '0', '--bind', '127.0.0.1']);
    let page;
    try {
      page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
      await page.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 8', { timeout: 20000, what: `${file}：出画面` });
      const s = await stats(page);
      check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
      check(s.width === width && s.height === height, `${file}：画面应为 ${width}x${height}，实际 ${s.width}x${s.height}`);
      const shown = await page.eval(`(function(points){
        var s = window.__castlink.stats(), el = document.getElementById(s.decoder === 'mse' ? 'mv' : 'v');
        var c = document.createElement('canvas'); c.width = s.width; c.height = s.height;
        var g = c.getContext('2d'); g.drawImage(el, 0, 0, s.width, s.height);
        return points.map(function(p){ var d = g.getImageData(p.x, p.y, 1, 1).data; return [d[0], d[1], d[2]]; }); })(${JSON.stringify(CALIBRATION.points.map(({ x, y }) => ({ x, y })))})`);
      const errors = shown.map((rgb, i) => Math.max(...rgb.map((v, k) => Math.abs(v - CALIBRATION.points[i].color[k]))));
      const worst = Math.max(...errors), at = errors.indexOf(worst);
      const where = `${JSON.stringify(CALIBRATION.points[at].color)} 显示成 ${JSON.stringify(shown[at])}`;
      if (declared && worst > TOLERANCE) failures.push(`${file}（码流写着 ${colorSpace}）：颜色应当对（各通道差 ≤ ${TOLERANCE}），最差的是 ${where}`);
      lines.push(`${file}（${declared ? `写着 ${colorSpace}，${colorRange}` : '没写颜色说明'}）：最大偏差 ${worst}${worst > TOLERANCE ? `（${where}）` : ''}`);
    } finally {
      if (page) await page.close();
      await server.stop();
    }
  }
  const report = `${expectDecoder}，${dir}：\n      ` + lines.join('\n      ');
  check(failures.length === 0, failures.join('；') + '\n      ' + report);
  return report;
}

/**
 * 码流中途换了尺寸（手机转屏、或将来按接收端的窗口改编码尺寸）：页面接着播，画面按新比例摆，触控按新比例换算。
 * 前 45 帧 320x240，后 45 帧 480x200，接成一条码流播一遍后静止。
 */
async function sizeChange({ bin, chrome }, { name, query, expectDecoder }) {
  const first = join(work, 'size-a.h264'), second = join(work, 'size-b.h264'), both = join(work, 'two-sizes.h264');
  const half = 45, W2 = 480, H2 = 200;
  makeSizedClip(first, W, H, half);
  makeSizedClip(second, W2, H2, half);
  writeFileSync(both, Buffer.concat([readFileSync(first), readFileSync(second)]));
  const server = await startServer(bin, ['--h264', both, '--start-on-viewer', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 5', { timeout: 20000, what: '出画面' });
    const early = await stats(page);
    if (early.framesIn < half) check(early.width === W && early.height === H, `前半段应为 ${W}x${H}，实际 ${early.width}x${early.height}`);
    await page.waitFor(`window.__castlink.stats().framesIn >= ${half * 2}`, { timeout: 20000, what: `收齐 ${half * 2} 帧` });
    await sleep(800);
    const s = await stats(page);
    const shown = await page.eval('window.__probe.read()');
    const seen = (await page.eval('window.__probe.seen')).map((entry) => entry[0]);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
    check(s.errors.length === 0 && page.exceptions.length === 0, `页面不应报错：${JSON.stringify(s.errors)} ${JSON.stringify(page.exceptions)}`);
    check(s.connects === 1, `换尺寸不应重连，实际连接了 ${s.connects} 次`);
    check(s.width === W2 && s.height === H2, `后半段应为 ${W2}x${H2}，实际 ${s.width}x${s.height}`);
    check(shown === half - 1, `播完后屏幕上应是后半段的最后一帧 #${half - 1}，实际是 #${shown}`);
    // 两段各自的帧号都是 0…44：整个过程里帧号只回头一次（换段的那一下），其余严格递增。
    const rewinds = seen.filter((value, index) => index > 0 && value <= seen[index - 1]).length;
    check(rewinds === 1, `帧号应只在换段时回头一次，实际回头 ${rewinds} 次：${seen.join(',')}`);
    check(seen.length >= half * 2 * 0.8, `应观察到绝大多数帧各自上屏（≥${half * 2 * 0.8}），实际 ${seen.length}`);
    if (expectDecoder === 'mse') {
      check(s.format && s.format.width === W2 && s.format.height === H2, `format 应跟着换成新尺寸：${JSON.stringify(s.format)}`);
    }
    const g = nativeSized(VIEW, 1, W2, H2);
    const c = s.content;
    check(c && near(c.l, g.content.l, 0.6) && near(c.t, g.content.t, 0.6) && near(c.w, g.content.w, 0.6) && near(c.h, g.content.h, 0.6),
      `内容区应按新比例摆成 ${JSON.stringify(g.content)}，实际 ${JSON.stringify(c)}`);
    await tapsLandWhereExpected(page, server, g, '换尺寸之后');
    return `${s.decoder}：${W}x${H} → ${W2}x${H2}，不重连、不报错，${half * 2} 帧里逐帧观察到 ${seen.length}，静止后停在后半段 #${shown}；` +
      '换尺寸之后点击 / 黑边 / 两指落点全对';
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 码流播一遍后静止：所有帧按序上屏，**最后一帧必须停在屏幕上**（界面静止后不能滞留在倒数第几帧）。
 * 顺带量端到端延迟（服务端发出该帧 → 浏览器里该帧上屏），并测触控。
 */
async function playOnce({ bin, clip, chrome }, { name, query, expectDecoder, host = '127.0.0.1', bind = '127.0.0.1', secure, extraScript = '', precondition }) {
  const server = await startServer(bin, ['--h264', clip, '--start-on-viewer', '--port', '0', '--bind', bind]);
  let page;
  try {
    page = await openPage(chrome, `http://${host}:${server.port}/${query}`, extraScript);
    if (precondition) await precondition(page);
    await page.waitFor(`window.__castlink && window.__castlink.stats().framesIn >= ${FRAMES}`, { timeout: 20000, what: `收齐 ${FRAMES} 帧` });
    await sleep(800);  // 码流已停：留出最后一帧上屏的时间
    const s = await stats(page);
    const shown = await page.eval('window.__probe.read()');
    const seen = await page.eval('window.__probe.seen');
    await page.screenshot(join(out, `${name}.png`));

    check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}（secure=${s.secure}, canWebCodecs=${s.canWebCodecs}）`);
    if (secure !== undefined) check(s.secure === secure, `isSecureContext 应为 ${secure}`);
    check(s.errors.length === 0, `页面不应报错：${JSON.stringify(s.errors)}`);
    check(page.exceptions.length === 0, `页面不应抛异常：${JSON.stringify(page.exceptions)}`);
    check(s.width === W && s.height === H, `画面应为 ${W}x${H}，实际 ${s.width}x${s.height}`);
    check(s.framesIn === FRAMES, `应收到 ${FRAMES} 帧，实际 ${s.framesIn}`);
    check(s.connects === 1, `应只连接一次，实际 ${s.connects}`);
    check(shown === FRAMES - 1, `码流静止后屏幕上应是最后一帧 #${FRAMES - 1}，实际是 #${shown}`);
    const indices = seen.map((entry) => entry[0]);
    check(indices.every((value, index) => index === 0 || value > indices[index - 1]), `上屏顺序应严格递增：${indices.join(',')}`);
    check(indices.length >= FRAMES * 0.8, `应观察到绝大多数帧各自上屏（≥${FRAMES * 0.8}），实际 ${indices.length}`);
    check(s.framesShown >= FRAMES * 0.8 && s.framesShown <= FRAMES,
      `页面自报的已上屏帧数应与像素观察到的相符：自报 ${s.framesShown}，像素观察 ${indices.length}`);
    if (expectDecoder === 'mse') {
      check(s.buffered.length === 1, `MSE 缓冲应是连续的一段：${JSON.stringify(s.buffered)}`);
      check(s.lag < 0.25, `播放头应贴着缓冲末尾，落后 ${s.lag.toFixed(3)}s`);
      check(s.format && s.format.codec.startsWith('avc1.') && s.format.width === W, `format 应带 SPS 里的 codec 与宽高：${JSON.stringify(s.format)}`);
    }

    const latencies = seen.filter(([index]) => server.sent.has(index)).map(([index, t]) => t - server.sent.get(index)).sort((p, q) => p - q);
    const touch = await exerciseTouch(page, server);
    const wheel = await exerciseWheel(page, server);
    return `${s.decoder} ${s.width}x${s.height}，${FRAMES} 帧按序上屏（逐帧观察到 ${indices.length}），静止后停在 #${shown}；` +
      `发出→上屏延迟 中位 ${percentile(latencies, 0.5).toFixed(0)}ms / p95 ${percentile(latencies, 0.95).toFixed(0)}ms / 最大 ${latencies[latencies.length - 1].toFixed(0)}ms；触控：${touch}；${wheel}`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/** 循环播放长跑：晚加入（流已在走）能出画面；延迟不累积；MSE 缓冲会被修剪而不是无限增长。 */
async function longRun({ bin, clip, chrome }, { name, query, expectDecoder, seconds }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    await sleep(700);  // 先让流走一会儿，再开浏览器：模拟「先开投屏、后开浏览器」
    const opened = Date.now();
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo && window.__probe.seen.length > 0', { timeout: 8000, what: '晚加入后出画面' });
    const firstPicture = Date.now() - opened;
    const changes = () => page.eval('window.__probe.seen.length');
    let previous = await stats(page), previousChanges = await changes(), maxLag = 0, maxQueue = 0, stalls = 0;
    const first = { shown: previous.framesShown, changes: previousChanges };
    let maxGap = 0;
    for (let second = 0; second < seconds; second++) {
      await sleep(1000);
      const s = await stats(page), nowChanges = await changes();
      maxGap = Math.max(maxGap, await liveGapFrames(page, server));
      maxLag = Math.max(maxLag, s.lag);
      maxQueue = Math.max(maxQueue, s.decodeQueue, s.queue);
      // 以像素为准：这一秒里屏幕上换了多少次画面。
      if (nowChanges - previousChanges < FPS * 0.6) stalls++;
      check(s.errors.length === 0, `第 ${second + 1} 秒页面报错：${JSON.stringify(s.errors)}`);
      previous = s; previousChanges = nowChanges;
    }
    const s = previous;
    const pixelFrames = previousChanges - first.changes, reportedFrames = s.framesShown - first.shown;
    check(Math.abs(pixelFrames - reportedFrames) <= pixelFrames * 0.1,
      `页面自报的上屏帧数应与像素观察相符：自报 ${reportedFrames}，像素 ${pixelFrames}`);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.connects === 1, `全程不应重连，实际连接 ${s.connects} 次`);
    check(stalls === 0, `每秒都应有新帧上屏，有 ${stalls} 秒没达到`);
    check(maxLag < 0.5, `延迟不应累积：播放头最多落后 ${maxLag.toFixed(3)}s`);
    check(maxGap <= 3, `画面内容不应落后：屏幕上的帧最多比刚发出的帧落后 ${maxGap} 帧`);
    check(maxQueue < 30, `不应积压：队列最多 ${maxQueue}`);
    let extra = '';
    if (expectDecoder === 'mse') {
      const span = s.buffered.length ? s.buffered[s.buffered.length - 1][1] - s.buffered[0][0] : 0;
      check(s.buffered.length === 1, `MSE 缓冲应保持连续：${JSON.stringify(s.buffered)}`);
      // 媒体时间线每帧占 1/60s：30fps 的流墙钟 1 秒只走 0.5 秒媒体时间。页面在「播放头前攒了 20 秒
      // 媒体时间」时修剪，即墙钟约 40 秒之后。
      if (seconds * FPS / 60 > 21) {
        check(s.trims >= 1, `媒体时间线已走 ${(seconds * FPS / 60).toFixed(0)}s，旧数据应被修剪过，实际 ${s.trims} 次`);
        check(span < 22, `缓冲不应无限增长：现有 ${span.toFixed(1)}s`);
      }
      check(s.seeks <= 1, `稳定播放时不该反复跳帧追赶，跳了 ${s.seeks} 次`);
      extra = `，缓冲 ${span.toFixed(1)}s（修剪 ${s.trims} 次，跳帧 ${s.seeks} 次）`;
    }
    return `${s.decoder} 连续 ${seconds}s：晚加入 ${firstPicture}ms 出画面，像素观察到 ${pixelFrames} 次换帧（页面自报 ${reportedFrames}），屏幕内容最多落后 ${maxGap} 帧，播放头最多落后 ${(maxLag * 1000).toFixed(0)}ms，队列最多 ${maxQueue}${extra}`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/** 服务端重启：页面应自动重连并恢复画面（解码器/MSE 缓冲全部重建）。 */
async function reconnect({ bin, clip, chrome }, { name, query, expectDecoder }) {
  let server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const port = server.port;
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '首次出画面' });
    await server.stop();
    await page.waitFor('window.__castlink.stats().ws !== 1', { timeout: 5000, what: '页面察觉断开' });
    const offlineStatus = (await stats(page)).status;
    check(offlineStatus.includes('重连'), `断开后状态栏应提示重连：${offlineStatus}`);
    server = await startServer(bin, ['--h264', clip, '--loop', '--port', String(port), '--bind', '127.0.0.1']);
    await page.waitFor('window.__castlink.stats().connects >= 2 && window.__castlink.stats().ws === 1', { timeout: 8000, what: '自动重连' });
    await page.waitFor('window.__castlink.stats().haveVideo', { timeout: 8000, what: '重连后重新出画面' });
    const seenBefore = await page.eval('window.__probe.seen.length');
    await sleep(2000);
    const s = await stats(page);
    const seenAfter = await page.eval('window.__probe.seen.length');
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(seenAfter - seenBefore > FPS, `重连后画面应继续变化：2 秒内只换了 ${seenAfter - seenBefore} 帧`);
    check(s.errors.length === 0, `重连后不应报错：${JSON.stringify(s.errors)}`);
    return `${s.decoder}：服务重启后自动重连（共连接 ${s.connects} 次），2 秒内上屏 ${seenAfter - seenBefore} 帧`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 「原始大小」（默认；地址里不用写什么）：一个画面像素正好一个屏幕像素，不缩放——缩放过的画面是
 * 糊的，所以默认不做。窗口比画面大时画面按原样居中、四周留黑；窗口的屏幕像素放不下才等比缩小。
 * 地址里加 `?size=fit` 才铺满（对照用的就是它）。高分屏上按屏幕像素算
 * （设备像素比 2 的屏，画面占的 CSS 像素是一半）。清不清楚从截图上量：条纹那一块相邻两列的亮度差，没缩放时
 * 接近一亮一暗，缩放过就糊掉。触控落点照样要准。
 */
async function nativeSize({ bin, chrome }, { name, query, expectDecoder }) {
  const MW = 320, MH = 240;
  const clip = join(work, 'striped-markers.h264');
  makeStripedMarkerClip(clip, MW, MH);
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  // 条纹那一块中间一行上相邻两列的亮度差的平均（截图的屏幕像素）。
  const contrast = (image, box) => {
    const y = Math.round((box.t + box.b) / 2), from = Math.round(box.l + (box.r - box.l) * 0.3), to = Math.round(box.l + (box.r - box.l) * 0.7);
    let sum = 0;
    for (let x = from; x < to; x++) sum += Math.abs(image.red(x + 1, y) - image.red(x, y));
    return sum / (to - from);
  };
  // 视口（CSS 像素）与设备像素比：比画面大、高分屏、设备像素比带小数、差一个像素（居中落不到整数）、正好、放不下。
  const sizes = [[640, 480, 1], [640, 480, 2], [400, 300, 1.5], [321, 241, 1], [MW, MH, 1], [300, 200, 1]];
  let page, plain;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 10', { timeout: 20000, what: '出画面' });
    check((await stats(page)).size === 'native', `地址里什么都没给，页面应是原始大小：${(await stats(page)).size}`);
    const lines = [];
    for (const [w, h, ratio] of sizes) {
      const what = `窗口 ${w}x${h}${ratio !== 1 ? `（设备像素比 ${ratio}）` : ''}`;
      await page.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: ratio, mobile: false });
      const g = nativeSized({ w, h }, ratio, MW, MH), c = g.content;
      await page.waitFor(`(function(){ var s = window.__castlink.stats(), r = s.content; return !!r && s.placed === '${g.native ? 'native' : 'fit'}' && ` +
        `Math.abs(r.l-${c.l})<0.6 && Math.abs(r.t-${c.t})<0.6 && Math.abs(r.w-${c.w})<0.6 && Math.abs(r.h-${c.h})<0.6; })()`,
        { timeout: 5000, what: `${what}：页面应按${g.native ? '原始大小' : '等比缩小'}摆在 ${JSON.stringify(c)}` });
      const shownBefore = (await stats(page)).framesShown;
      await page.waitFor(`window.__castlink.stats().framesShown >= ${shownBefore + 3}`, { timeout: 5000, what: `${what}：改完大小后画面还在走` });
      const image = readPixels(await page.screenshot(join(out, `${name}-${w}x${h}@${ratio}.png`)));
      const box = brightBox(image);
      const expected = { l: c.l * ratio, t: c.t * ratio, r: (c.l + c.w) * ratio, b: (c.t + c.h) * ratio };
      // 原始大小时一个像素都不该差；缩小的那一档边上允许差一点。
      const slack = g.native ? 0.01 : 2 * ratio;
      for (const edge of ['l', 't', 'r', 'b']) {
        check(Math.abs(box[edge] - expected[edge]) <= slack, `${what}：画面应画在 ${JSON.stringify(expected)}，截图里是 ${JSON.stringify(box)}`);
      }
      const sharp = contrast(image, box);
      if (g.native) check(sharp > 150, `${what}：没缩放的话条纹相邻两列应一亮一暗（亮度差 > 150），实际 ${sharp.toFixed(0)}`);
      await tapsLandWhereExpected(page, server, g, what);
      lines.push(`${w}x${h}${ratio !== 1 ? '@' + ratio : ''}→${g.native ? '原样' : '缩小'} ${Math.round(expected.r - expected.l)}x${Math.round(expected.b - expected.t)}（条纹 ${sharp.toFixed(0)}）`);
    }
    const s = await stats(page);
    check(s.decoder === expectDecoder, `应走 ${expectDecoder} 路径，实际 ${s.decoder}`);
    check(s.errors.length === 0 && page.exceptions.length === 0, `页面不应报错：${JSON.stringify(s.errors)} ${JSON.stringify(page.exceptions)}`);

    // 对照：同一个窗口给 size=fit（铺满），画面被放大两倍，条纹糊掉——量得出差别，这条用例才算数。
    plain = await openPage(chrome, `http://127.0.0.1:${server.port}/${query ? query + '&size=fit' : '?size=fit'}`);
    await plain.send('Emulation.setDeviceMetricsOverride', { width: 640, height: 480, deviceScaleFactor: 1, mobile: false });
    await plain.waitFor('window.__castlink && window.__castlink.stats().framesShown >= 10', { timeout: 20000, what: '对照页出画面' });
    const filled = await stats(plain);
    check(filled.size === 'fit' && filled.placed === 'fit', `给了 size=fit 时应是铺满：${JSON.stringify({ size: filled.size, placed: filled.placed })}`);
    const stretched = readPixels(await plain.screenshot(join(out, `${name}-fit-640x480.png`)));
    const stretchedBox = brightBox(stretched);
    check(stretchedBox.r - stretchedBox.l === 640 && stretchedBox.b - stretchedBox.t === 480, `铺满时画面应占满 640x480：${JSON.stringify(stretchedBox)}`);
    const soft = contrast(stretched, stretchedBox);
    check(soft < 110, `铺满（放大两倍）时条纹应糊掉（亮度差 < 110），实际 ${soft.toFixed(0)}`);
    return `${s.decoder}：${lines.join('，')}；原样的每一档截图里画面一个像素不差、条纹没糊，点击 / 黑边 / 两指落点全对；` +
      `对照（铺满、放大两倍）条纹 ${soft.toFixed(0)}`;
  } finally {
    if (plain) await plain.close();
    if (page) await page.close();
    await server.stop();
  }
}

/** 每载入一次文档记一笔。记在会话存储里：跟着标签页走，重新载入不清。 */
const COUNT_LOADS = `(function(){
  try{ sessionStorage.setItem('__loads', String(Number(sessionStorage.getItem('__loads') || 0) + 1)); }catch(e){}
})();`;

/**
 * 手机上的 App 更新过、浏览器里开着的那一页还是旧的（车机上的页面一开就是好几天）：页面连上之后发现手机在
 * 问候里报的版本和自己身上的不一样，自己重新载入一次拿新页面，不用人去刷新。同一版只试一次——重新载入
 * 回来要是还对不上（这里就是：服务端报的是个假版本，页面怎么载入都还是原来那一页），照旧用着，不没完没了
 * 地转；手机再换一版，再试一次。
 */
async function pageReloadsAfterAppUpdate({ bin, clip, chrome }) {
  const loads = (page) => page.eval('Number(sessionStorage.getItem("__loads"))');
  const playing = 'window.__castlink && window.__probe && window.__probe.seen.length > 15';
  let server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const port = server.port;
  const restart = async (version) => {
    await server.stop();
    server = await startServer(bin, ['--h264', clip, '--loop', '--port', String(port), '--bind', '127.0.0.1', '--page-version', version]);
  };
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${port}/`, COUNT_LOADS);
    await page.waitFor(playing, { timeout: 10000, what: '首次出画面' });
    await sleep(1500);
    check(await loads(page) === 1, `版本对得上的时候不该重新载入：载入了 ${await loads(page)} 次`);

    // 服务换成「报另一个版本」的重新起来：页面重连上、发现对不上，重新载入一次，接着出画面。
    await restart('app-updated-once');
    await page.waitFor('Number(sessionStorage.getItem("__loads")) >= 2', { timeout: 12000, what: '页面发现版本不一样、重新载入' });
    await page.waitFor(playing, { timeout: 10000, what: '重新载入之后出画面' });
    await sleep(3000);
    check(await loads(page) === 2, `同一版只该重新载入一次（载入回来还对不上也不再转）：载入了 ${await loads(page)} 次`);
    const settled = await stats(page);
    check(settled.ws === 1 && settled.haveVideo, `重新载入之后应连着、有画面：${JSON.stringify({ ws: settled.ws, haveVideo: settled.haveVideo, status: settled.status })}`);
    check(settled.errors.length === 0, `不应报错：${JSON.stringify(settled.errors)}`);

    // 同一版的服务再重启一次（平常的断线重连）：不再重新载入。
    await restart('app-updated-once');
    await page.waitFor('window.__castlink.stats().connects >= 2 && window.__castlink.stats().haveVideo', { timeout: 12000, what: '同一版重启后重连出画面' });
    await sleep(1500);
    check(await loads(page) === 2, `同一版再连上不该重新载入：载入了 ${await loads(page)} 次`);

    // 手机又换了一版：再试一次。
    await restart('app-updated-twice');
    await page.waitFor('Number(sessionStorage.getItem("__loads")) >= 3', { timeout: 12000, what: '又换了一版、再重新载入一次' });
    await page.waitFor(playing, { timeout: 10000, what: '第二次重新载入之后出画面' });
    await sleep(1500);
    check(await loads(page) === 3, `换了一版只该再载入一次：载入了 ${await loads(page)} 次`);
    await page.screenshot(join(out, 'page-reloads-after-app-update.png'));
    return '版本对得上不重新载入；手机报了另一版 → 页面自己重新载入 1 次、接着出画面；同一版再连上不再载入；又换一版 → 再载入 1 次';
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 夹在页面和服务中间的一段线，能演两种「对面没了、自己这头却不知道」：
 * - `goSilent()`：已经连着的连接从此两头都不再转发，也不关——像手机掉了一次网、或者手机上的 App 重开过，
 *   浏览器这头的连接看着还在，发什么都没有回音。之后新连进来的照常转发。
 * - `stall(true)`：新连进来的收下、不往后转——像手机上的 App 被系统挂起，口还开着，没人应。`stall(false)` 恢复。
 * - `refuse(true)`：新连进来的当场掐掉——像手机上这一遍停了、口关了。`refuse(false)` 恢复。
 * `arrivals` 是每条连接连进来的时刻（毫秒），不管后来怎么处置。
 */
async function startLineInTheMiddle(targetPort) {
  const pairs = new Set();
  const arrivals = [];
  let stalled = false, refusing = false;
  const listener = createTCPServer((client) => {
    arrivals.push(Date.now());
    client.on('error', () => {});
    if (refusing) { client.destroy(); return; }
    const pair = { client, upstream: null, silent: false };
    pairs.add(pair);
    client.on('close', () => { if (pair.upstream) pair.upstream.destroy(); pairs.delete(pair); });
    if (stalled) { client.on('data', () => {}); return; }
    const upstream = connectTCP(targetPort, '127.0.0.1');
    pair.upstream = upstream;
    upstream.on('error', () => {});
    upstream.on('close', () => { if (!pair.silent) client.destroy(); });
    client.on('data', (chunk) => { if (!pair.silent) upstream.write(chunk); });
    upstream.on('data', (chunk) => { if (!pair.silent) client.write(chunk); });
  });
  await new Promise((resolve) => listener.listen(0, '127.0.0.1', resolve));
  return {
    port: listener.address().port,
    arrivals,
    goSilent() { for (const pair of pairs) pair.silent = true; },
    /** 把现有的连接一下掐断（两头都看得见断了）；之后新来的照常接。 */
    cut() { for (const pair of pairs) { pair.client.destroy(); if (pair.upstream) pair.upstream.destroy(); } },
    stall(on) { stalled = on; },
    refuse(on) { refusing = on; },
    async stop() {
      for (const pair of pairs) { pair.client.destroy(); if (pair.upstream) pair.upstream.destroy(); }
      await new Promise((resolve) => listener.close(resolve));
    },
  };
}

/**
 * 对面没了、浏览器这头的连接却还「连着」（真机上出过：手机掉了一次网、App 又重开了，页面守着那条死连接
 * 45 秒一帧没收到，而新的一遍早就在出画面）。页面每秒问候一句，连着三句没有任何回音就撇开这条连接
 * 另起一条；正在连的 5 秒连不上也撇开重来。
 */
async function staleConnection({ bin, clip, chrome }, { name, query, expectDecoder }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const line = await startLineInTheMiddle(server.port);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${line.port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '首次出画面' });
    const first = await stats(page);
    check(first.connects === 1 && first.abandoned === 0, `开头应只连了一次、没撇开过：${JSON.stringify({ connects: first.connects, abandoned: first.abandoned })}`);
    // 连着的时候不该误判：守 9 秒（够问四句），一次都不该撇开。
    await sleep(9000);
    const steady = await stats(page);
    check(steady.abandoned === 0 && steady.connects === 1, `好好连着的 9 秒里不该撇开重连：${JSON.stringify({ connects: steady.connects, abandoned: steady.abandoned })}`);

    // 一、连着的那条连接悄悄死了：新的连接进得来。
    line.goSilent();
    const wentSilent = Date.now();
    await page.waitFor('window.__castlink.stats().abandoned >= 1', { timeout: 12000, what: '页面发现这条连接没有回音了' });
    const noticedAfter = Date.now() - wentSilent;
    await page.waitFor('window.__castlink.stats().connects >= 2 && window.__castlink.stats().ws === 1', { timeout: 6000, what: '另起一条连接' });
    const seenBefore = await page.eval('window.__probe.seen.length');
    await page.waitFor(`window.__probe.seen.length > ${seenBefore} + 15`, { timeout: 8000, what: '新连接上重新出画面' });
    const backAfter = Date.now() - wentSilent;
    check(noticedAfter <= 5500, `应在问三句没回音之后（约 3–4 秒）发现，实际 ${noticedAfter}ms`);

    // 二、连着的又死了，而且新连接连得上、没人应（App 被挂起）：页面 5 秒连不上就重来，对面一回来马上接上。
    line.stall(true);
    line.goSilent();
    const before = await stats(page);
    await page.waitFor(`window.__castlink.stats().abandoned >= ${before.abandoned} + 2`, { timeout: 20000, what: '死连接撇开一次、连不上的那一条再撇开一次' });
    const waiting = await stats(page);
    check(waiting.status.includes('重连'), `对面没人应的时候状态栏应写着在重连：${waiting.status}`);
    line.stall(false);
    const healed = Date.now();
    await page.waitFor(`window.__castlink.stats().connects > ${before.connects} && window.__castlink.stats().ws === 1`, { timeout: 9000, what: '对面回来之后连上' });
    const seenStalled = await page.eval('window.__probe.seen.length');
    await page.waitFor(`window.__probe.seen.length > ${seenStalled} + 15`, { timeout: 8000, what: '对面回来之后重新出画面' });
    const healedAfter = Date.now() - healed;

    const s = await stats(page);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.errors.length === 0, `不应报错：${JSON.stringify(s.errors)}`);
    return `${s.decoder}：连接悄悄死掉后 ${noticedAfter}ms 发现、${backAfter}ms 重新出画面；对面没人应时每 5 秒重来，对面回来后 ${healedAfter}ms 重新出画面（共连接 ${s.connects} 次，撇开 ${s.abandoned} 次）`;
  } finally {
    if (page) await page.close();
    await line.stop();
    await server.stop();
  }
}

/**
 * 好好连着的连接掉了（手机的 Wi‑Fi 闪了一下、手机上停了又开）：对面多半马上就回来，页面头三次试得紧
 * （0.3 / 0.5 / 0.7 秒，各 ±20%），三次都连不上才回到平时的每 1.5 秒一次；一连上这个数就清掉。刚连上不到
 * 5 秒就掉的不算「好好连着」，照旧等 1.5 秒——连上就被掐的观众不该因此连得更勤。
 * 量的是连接连到中间那段线上的时刻，不是页面自己报的数。
 */
async function quickReconnect({ bin, clip, chrome }, { name, query, expectDecoder }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const line = await startLineInTheMiddle(server.port);
  let page;
  const picture = async (what) => {
    const seen = await page.eval('window.__probe.seen.length');
    await page.waitFor(`window.__castlink.stats().ws === 1 && window.__probe.seen.length > ${seen} + 15`, { timeout: 8000, what });
  };
  try {
    page = await openPage(chrome, `http://127.0.0.1:${line.port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '首次出画面' });
    await sleep(5500);

    // 一、连了 5 秒以上的连接被掐断，对面还在：0.3 秒左右连回来。
    let from = line.arrivals.length, cutAt = Date.now();
    line.cut();
    await page.waitFor('window.__castlink.stats().connects >= 2', { timeout: 5000, what: '掐断之后连回来' });
    const quick = line.arrivals[from] - cutAt;
    check(quick >= 200 && quick <= 650, `好好连着的连接掉了，应在 0.3 秒左右连回来：${quick}ms`);
    await picture('连回来之后重新出画面');

    // 二、刚连上（不到 5 秒）又被掐断：不算好好连着，照旧等 1.5 秒左右。
    from = line.arrivals.length; cutAt = Date.now();
    line.cut();
    await page.waitFor('window.__castlink.stats().connects >= 3', { timeout: 6000, what: '第二次掐断之后连回来' });
    const usual = line.arrivals[from] - cutAt;
    check(usual >= 1150 && usual <= 2600, `刚连上就掉的应等 1.5 秒左右再连：${usual}ms`);
    await picture('第二次连回来之后重新出画面');
    await sleep(5500);

    // 三、好好连着的掉了，而且对面的口关着：头三次 0.3 / 0.5 / 0.7 秒，之后每 1.5 秒一次。
    from = line.arrivals.length; cutAt = Date.now();
    line.refuse(true);
    line.cut();
    const deadline = Date.now() + 12000;
    while (line.arrivals.length < from + 5 && Date.now() < deadline) await sleep(50);
    const tries = line.arrivals.slice(from, from + 5);
    check(tries.length === 5, `口关着的 12 秒里应试了至少 5 次，实际 ${tries.length} 次`);
    const gaps = tries.map((at, i) => at - (i ? tries[i - 1] : cutAt));
    const wanted = [[200, 650], [350, 900], [500, 1100], [1150, 2600], [1150, 2600]];
    gaps.forEach((gap, i) => check(gap >= wanted[i][0] && gap <= wanted[i][1], `第 ${i + 1} 次试的间隔应在 ${wanted[i][0]}–${wanted[i][1]}ms：${JSON.stringify(gaps)}`));
    const waiting = await stats(page);
    check(waiting.status.includes('重连'), `连不上的时候状态栏应写着在重连：${waiting.status}`);
    line.refuse(false);
    await picture('对面的口开了之后重新出画面');

    await sleep(5500);

    // 四、好好连着的那条悄悄死了（没有回音、也没人关它），页面自己撇开的：照样头三次试得紧。撇开的那一刻这段线上
    // 看不见，所以只量各次之间的间隔——撇开后第一次 0.3 秒，接着 0.5、0.7，再往后 1.5。
    from = line.arrivals.length;
    const abandonedBefore = (await stats(page)).abandoned;
    line.refuse(true);
    line.goSilent();
    await page.waitFor(`window.__castlink.stats().abandoned > ${abandonedBefore}`, { timeout: 12000, what: '页面发现这条连接没有回音了' });
    const silentDeadline = Date.now() + 12000;
    while (line.arrivals.length < from + 4 && Date.now() < silentDeadline) await sleep(50);
    const after = line.arrivals.slice(from, from + 4);
    check(after.length === 4, `撇开之后的 12 秒里应试了至少 4 次，实际 ${after.length} 次`);
    const between = after.slice(1).map((at, i) => at - after[i]);
    const expected = [[350, 900], [500, 1100], [1150, 2600]];
    between.forEach((gap, i) => check(gap >= expected[i][0] && gap <= expected[i][1], `撇开之后第 ${i + 1}、${i + 2} 次试之间应隔 ${expected[i][0]}–${expected[i][1]}ms：${JSON.stringify(between)}`));
    line.refuse(false);
    await picture('悄悄死掉的那条撇开之后、对面的口开了，重新出画面');

    const s = await stats(page);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.errors.length === 0, `不应报错：${JSON.stringify(s.errors)}`);
    return `${s.decoder}：好好连着的掉了 ${quick}ms 连回来；刚连上就掉的 ${usual}ms；口关着时各次间隔 ${gaps.join(' / ')}ms；悄悄死掉的撇开之后各次间隔 ${between.join(' / ')}ms（共连接 ${s.connects} 次，撇开 ${s.abandoned} 次）`;
  } finally {
    if (page) await page.close();
    await line.stop();
    await server.stop();
  }
}

/**
 * 真手机平时很久才出一个关键帧——画面静着的时候我们也不去要（每要一个，整幅画面都要糊一下）。这样缓冲里
 * 一组帧可以有上千帧，页面要跳到最新（从后台回来、落后太多）就得从那个关键帧一路解过来，解的工夫里又落后了。
 * 所以页面要跳、离上一个关键帧又远（120 帧以上）的时候，自己向手机要一个，它到了直接跳到它上面、从它解起。
 *
 * 一、服务端应请求出关键帧（`--keyframe-on-request`：跳到码流里往后最近的那个关键帧接着播），码流 900 帧只有
 *    开头一个关键帧。看到离关键帧 150 帧以上 → 到后台 3 秒再回来：页面要了一个、服务端收到了、页面跳到了它上面，
 *    很快追上最新。紧接着（离关键帧很近）再到后台、回来：不该再要。
 * 二、服务端不应（现成的码流，要了也不来）：页面照样自己追上；两秒里只要一次；要了三秒还没来、之后码流里自己
 *    轮到的那个关键帧不再当成「要来的」去跳。
 */
async function mseKeyframeOnDemand({ bin, chrome }) {
  const long = join(work, 'long-group-900.h264'), short = join(work, 'long-group-300.h264');
  makeLongGroupClip(long, 900);
  makeLongGroupClip(short, 300);
  const away = async (page, ms) => {
    await page.windowState('minimized');
    await page.waitFor('document.hidden === true', { timeout: 5000, what: '页面进入后台' });
    await sleep(ms);
    await page.windowState('normal');
    await page.waitFor('document.hidden === false', { timeout: 5000, what: '页面回到前台' });
    return Date.now();
  };
  const caughtUp = 'window.__castlink.stats().lag < 0.25 && !window.__castlink.stats().paused';
  let server = await startServer(bin, ['--h264', long, '--loop', '--keyframe-on-request', '--port', '0', '--bind', '127.0.0.1']);
  let page, summary;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/?decoder=mse`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '首次出画面' });
    await page.waitFor('window.__castlink.stats().sinceKey >= 150', { timeout: 12000, what: '离上一个关键帧 150 帧以上' });
    const before = await stats(page);
    const requests = server.keyframeRequests;
    check(before.keysAsked === 0 && before.keyJumps === 0, `好好放着的时候不该要关键帧：${JSON.stringify({ asked: before.keysAsked, jumps: before.keyJumps })}`);
    let back = await away(page, 3000);
    await page.waitFor(`window.__castlink.stats().keyJumps > ${before.keyJumps}`, { timeout: 3000, what: '回到前台：要来的关键帧到了，跳到它上面' });
    // 跳到的确实是那个关键帧：播放头不在它前面（落到它前面就又得从上一个关键帧解过来）。
    const landed = await page.eval('(function(){ var s = window.__castlink.stats(); return [s.currentTime, s.lastKey]; })()');
    check(landed[1] >= 0 && landed[0] >= landed[1], `应跳到要来的那个关键帧上：播放头在 ${landed[0].toFixed(3)}，关键帧在 ${landed[1].toFixed(3)}`);
    await page.waitFor(caughtUp, { timeout: 3000, what: '回到前台后追上最新' });
    const caught = Date.now() - back;
    const after = await stats(page);
    check(after.keysAsked === before.keysAsked + 1, `离关键帧远的时候回到前台，应正好要一个关键帧：${before.keysAsked} → ${after.keysAsked}`);
    check(server.keyframeRequests === requests + 1, `服务端应正好多收到一次要关键帧：${requests} → ${server.keyframeRequests}`);
    check(after.keyJumps === before.keyJumps + 1, `应正好跳到要来的关键帧上一次：${before.keyJumps} → ${after.keyJumps}`);
    check(after.sinceKey < 90, `要来的关键帧到了之后，离关键帧应很近：${after.sinceKey} 帧`);
    check(caught <= 1500, `回到前台后应很快追上最新：${caught}ms`);
    // 紧接着再来一次：离关键帧很近，不该再要。
    back = await away(page, 1000);
    await page.waitFor(caughtUp, { timeout: 3000, what: '第二次回到前台后追上最新' });
    await sleep(500);
    const near = await stats(page);
    check(near.keysAsked === after.keysAsked && near.keyJumps === after.keyJumps, `离关键帧近的时候回到前台不该再要：${JSON.stringify({ asked: near.keysAsked, jumps: near.keyJumps, sinceKey: near.sinceKey })}`);
    check(server.keyframeRequests === requests + 1, `服务端不该再收到要关键帧：${server.keyframeRequests - requests} 次`);
    check(near.errors.length === 0, `不应报错：${JSON.stringify(near.errors)}`);
    await page.screenshot(join(out, 'mse-keyframe-on-demand.png'));
    summary = `离关键帧 ${before.sinceKey}+ 帧时回到前台：要了 1 个关键帧、跳到它上面，${caught}ms 追上最新；离得近时不再要`;
    await page.close(); page = null;
    await server.stop();

    // 二、要了也不来的服务端。码流 300 帧一圈（10 秒）。
    server = await startServer(bin, ['--h264', short, '--loop', '--start-on-viewer', '--port', '0', '--bind', '127.0.0.1']);
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/?decoder=mse`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '首次出画面（第二段）' });
    await page.waitFor('window.__castlink.stats().sinceKey >= 125', { timeout: 12000, what: '离上一个关键帧 125 帧以上（第二段）' });
    const quiet = await stats(page);
    await away(page, 300);
    await page.waitFor(`window.__castlink.stats().keysAsked === ${quiet.keysAsked} + 1`, { timeout: 2000, what: '回到前台要了一个关键帧（第二段）' });
    await away(page, 300);
    await page.waitFor(caughtUp, { timeout: 4000, what: '要的关键帧没来，页面自己追上最新' });
    const twice = await stats(page);
    check(twice.keysAsked === quiet.keysAsked + 1, `两秒里只要一次：${quiet.keysAsked} → ${twice.keysAsked}`);
    // 等码流自己轮到开头的那个关键帧（离要的那一下早过了三秒）：不该当成「要来的」去跳。
    await page.waitFor('window.__castlink.stats().sinceKey < 60', { timeout: 12000, what: '码流自己轮到的那个关键帧' });
    await sleep(300);
    const later = await stats(page);
    check(later.keyJumps === quiet.keyJumps, `要了三秒还没来的不算数了：之后自己轮到的关键帧不该去跳：${quiet.keyJumps} → ${later.keyJumps}`);
    check(later.errors.length === 0, `不应报错：${JSON.stringify(later.errors)}`);
    return `${summary}；服务端不应时页面自己追上、两秒里只要一次、过了三秒才来的关键帧不去跳`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 页面切到后台几秒再回到前台（车机切 App / 电脑切标签页）：回来后必须立刻是最新画面。
 * MSE 在后台时浏览器不渲染视频、媒体时钟会空转，处理不好的话回来后画面会冻住很久。
 */
async function backgroundResume({ bin, clip, chrome }, { name, query, expectDecoder }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 30', { timeout: 10000, what: '首次出画面' });
    await page.windowState('minimized');
    await page.waitFor('document.hidden === true', { timeout: 5000, what: '页面进入后台' });
    // 4.3 秒 = 129 帧，不是 90 帧循环的整数倍：若回来后画面是「隐藏前那一帧」，新鲜度检查一定能看出来。
    await sleep(4300);
    const inBackground = await stats(page);
    await page.windowState('normal');
    await page.waitFor('document.hidden === false', { timeout: 5000, what: '页面回到前台' });
    const resumed = Date.now();
    // 连续 10 次采样（约 300ms）都紧跟最新帧才算追平，排除循环码流偶然撞上同一序号。
    let streak = 0, caughtUpAfter = -1, lastGap = Infinity;
    while (Date.now() - resumed < 4000) {
      lastGap = await liveGapFrames(page, server);
      streak = lastGap <= 3 ? streak + 1 : 0;
      if (streak === 1) caughtUpAfter = Date.now() - resumed;
      if (streak >= 10) break;
      await sleep(30);
    }
    const before = await page.eval('window.__probe.seen.length');
    await sleep(1000);
    const after = await page.eval('window.__probe.seen.length');
    const s = await stats(page);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(inBackground.framesIn > 60, `后台期间数据应继续到达（收到 ${inBackground.framesIn} 帧）`);
    check(streak >= 10, `回到前台 4 秒内应追回并保持最新画面；仍落后 ${lastGap} 帧（lag=${s.lag.toFixed(2)}s, seeks=${s.seeks}）`);
    check(caughtUpAfter <= 1000, `应在 1 秒内追回最新画面，实际 ${caughtUpAfter}ms`);
    check(after - before >= FPS * 0.6, `回到前台后画面应持续前进：1 秒内换了 ${after - before} 帧`);
    check(s.errors.length === 0, `不应报错：${JSON.stringify(s.errors)}`);
    check(s.connects === 1, `切后台不该导致重连，实际连接 ${s.connects} 次`);
    return `${s.decoder}：后台 4.3s（期间照常收到 ${inBackground.framesIn} 帧），回到前台 ${caughtUpAfter}ms 即为最新画面，随后 1 秒上屏 ${after - before} 帧`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/** 页面被整个冻结（浏览器回收后台页）：连接会断，解冻后应自动重连、数据恢复流动。 */
async function freezeRecovers({ bin, clip, chrome }, { query, expectDecoder }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 30', { timeout: 10000, what: '首次出画面' });
    await page.send('Page.setWebLifecycleState', { state: 'frozen' });
    await sleep(3300);
    await page.send('Page.setWebLifecycleState', { state: 'active' });
    // 解冻后页面在无头模式下保持 hidden，没法看像素；这里只验证数据流恢复。
    await page.waitFor('window.__castlink.stats().ws === 1', { timeout: 10000, what: '解冻后连接可用' });
    const before = (await stats(page)).framesIn;
    await sleep(1500);
    const s = await stats(page);
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.framesIn - before >= FPS * 0.6, `解冻后应继续收到帧：1.5 秒内只收到 ${s.framesIn - before} 帧`);
    return `${s.decoder}：冻结 3.3s 后数据恢复流动（共连接 ${s.connects} 次），1.5 秒内收到 ${s.framesIn - before} 帧`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 60fps 下的卡顿 + 突发：把服务进程暂停 400ms 再恢复，积压的 24 帧会一起涌到浏览器。
 * 画面必须随即回到最新——不能把这 400ms 变成此后一直存在的延迟（60fps 时时间线与实时等速，
 * 若每帧固定占 1/60s，突发带来的缓冲永远消不掉）。
 */
async function burst({ bin, clip60, chrome }, { name, query, expectDecoder }) {
  const frames = 180, fps = 60;
  const server = await startServer(bin, ['--h264', clip60, '--loop', '--port', '0', '--bind', '127.0.0.1'], fps);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    await page.waitFor('window.__castlink && window.__probe.seen.length > 60', { timeout: 10000, what: '首次出画面' });
    const settle = async (label) => {
      let worst = 0;
      for (let sample = 0; sample < 20; sample++) { worst = Math.max(worst, await liveGapFrames(page, server, frames)); await sleep(25); }
      return worst;
    };
    const before = await settle();
    const calm = await stats(page);
    const lags = [];
    for (let round = 0; round < 3; round++) {
      server.child.kill('SIGSTOP');
      await sleep(400);
      server.child.kill('SIGCONT');
      await sleep(350);  // 给突发留 350ms 消化
      lags.push((await stats(page)).lag);
    }
    const after = await settle();
    const s = await stats(page);
    await page.screenshot(join(out, `${name}.png`));
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.errors.length === 0, `不应报错：${JSON.stringify(s.errors)}`);
    check(s.connects === 1, `卡顿不该导致重连，实际连接 ${s.connects} 次`);
    check(before <= 4, `卡顿前屏幕内容应紧跟最新帧，落后 ${before} 帧`);
    check(after <= before + 2, `三次卡顿+突发之后延迟不应变大：卡顿前最多落后 ${before} 帧，之后最多落后 ${after} 帧（各次突发后 lag=${lags.map((v) => v.toFixed(2)).join('/')}s）`);
    // 页面自己数的「按帧到的间隔，屏上最多画得下几帧」（向手机自报里的 framesFit）：涌进来的那 24 帧挤在一起到，
    // 画得下的只有头一帧——三次下来，这个数比收到的帧数至少少三十来帧。匀着到的时候两个数几乎一样（demo-* 里核）。
    const crowdedOut = (s.framesIn - calm.framesIn) - (s.fit - calm.fit);
    check(crowdedOut >= 30, `三次各涌进 24 帧，「画得下的」应比收到的少三十帧以上，实际少 ${crowdedOut}（收到 ${s.framesIn - calm.framesIn}，画得下 ${s.fit - calm.fit}）`);
    return `${s.decoder} @60fps：三次「停 400ms 再涌出 24 帧」后，屏幕内容最多落后 ${after} 帧（卡顿前 ${before} 帧），` +
      `各次突发 350ms 后播放头落后 ${lags.map((v) => (v * 1000).toFixed(0)).join('/')}ms` + (expectDecoder === 'mse' ? `，跳帧 ${s.seeks} 次` : '') +
      `；这一段收到 ${s.framesIn - calm.framesIn} 帧，页面数的「画得下的」${s.fit - calm.fit} 帧`;
  } finally {
    if (page) await page.close();
    try { server.child.kill('SIGCONT'); } catch {}
    await server.stop();
  }
}

/**
 * 接近真实的负载：ffmpeg 实时编码的 1080p60 复杂动态图样（`--demo`）。
 * 60fps 时「每帧声明 1/60s」的时间线与实时等速、没有余量，是 MSE 路径最吃紧的情况。
 */
/**
 * 演示码流放几秒，看快慢。
 * `steadyLossKnown`：MSE 这条路上匀速 30 帧，Chrome 会少画一成半到两成（两档：几乎全画，或者只画八成多；
 * 机器越闲越容易落在少画的那一档）。原因是每帧在 MSE 时间线上最多占 1/60 秒，30 帧流每帧只占半个间隔，
 * 播放头每帧都在缓冲末尾停半帧，已定不改。带这个记号的
 * 用例上屏的线放在收到的 75%（平时 90%），每秒算不算卡的线放在七成（平时八成）；落在 75%–90% 之间照过，
 * 收场那一行写明。再低就不是已知的那一档了，照样失败。
 */
async function demoStream({ bin, chrome }, { name, query, expectDecoder, size, fps, seconds, steadyLossKnown = false }) {
  const [width, height] = size.split('x').map(Number);
  const server = await startServer(bin, ['--demo', '--size', size, '--port', '0', '--bind', '127.0.0.1'], fps);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    // 演示码流每 2 秒一个 IDR：新开的浏览器最多等这么久。
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo && window.__castlink.stats().framesShown > 5', { timeout: 15000, what: '出画面' });
    let previous = await stats(page), maxLag = 0, minLag = 0, maxQueue = 0, slowSeconds = 0;
    const first = previous;
    const started = Date.now();
    const crowdWatch = watchCrowding();
    const shownShare = steadyLossKnown ? 0.75 : 0.9, slowShare = steadyLossKnown ? 0.7 : 0.8;
    for (let second = 0; second < seconds; second++) {
      await sleep(1000);
      const s = await stats(page);
      maxLag = Math.max(maxLag, s.lag); minLag = Math.min(minLag, s.lag);
      maxQueue = Math.max(maxQueue, s.decodeQueue, s.queue);
      if (s.framesShown - previous.framesShown < fps * slowShare) slowSeconds++;
      check(s.errors.length === 0, `第 ${second + 1} 秒页面报错：${JSON.stringify(s.errors)}`);
      previous = s;
    }
    const s = previous, elapsed = (Date.now() - started) / 1000;
    // 量的这几秒机器上有多挤（量不了的系统上是 null）。下面看快慢的那几条没过、而这几秒别人正忙着，算「没法判」
    // 而不是失败：浏览器抢不到核时量出来的是机器。走哪条解码路径、画面多大、重没重连这些不看快慢的照常判。
    const crowd = crowdWatch.finish();
    const timed = (condition, message) => {
      if (condition) return;
      if (crowd && crowd.crowded) throw new TooCrowded(`${message}——这几秒机器太挤，没法判：${crowd.text}`);
      throw new CheckFailed(crowd ? `${message}（这几秒机器上${crowd.text}，不算挤）` : message);
    };
    await page.screenshot(join(out, `${name}.png`));
    const inRate = (s.framesIn - first.framesIn) / elapsed, shownRate = (s.framesShown - first.framesShown) / elapsed;
    check(s.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${s.decoder}`);
    check(s.width === width && s.height === height, `画面应为 ${size}，实际 ${s.width}x${s.height}`);
    check(s.connects === 1, `全程不应重连，实际 ${s.connects} 次`);
    timed(inRate > fps * 0.9, `应以约 ${fps}fps 收到帧，实际 ${inRate.toFixed(1)}`);
    // 显示器 60Hz：再多的帧每秒也最多呈现 60 帧。
    const presentable = Math.min(inRate, 60);
    const shownFloor = presentable * shownShare;
    timed(shownRate > shownFloor, `上屏应不少于收到的 ${shownShare * 100}%（${shownFloor.toFixed(1)}fps），实际 ${shownRate.toFixed(1)}（收到 ${inRate.toFixed(1)}）`);
    const lossNote = shownRate > presentable * 0.9 ? ''
      : `；上屏只有收到的 ${(100 * shownRate / presentable).toFixed(0)}%——匀速 30 帧在 MSE 上少画的那一档，已知，没改`;
    // 默认 10 秒里最多容 1 秒；长跑按 2% 放宽（机器上别的负载偶尔会抢走一秒）。
    const slowAllowed = Math.max(1, Math.floor(seconds * 0.02));
    timed(slowSeconds <= slowAllowed, `不应卡顿：有 ${slowSeconds} 秒上屏不足 ${fps * slowShare} 帧（容许 ${slowAllowed} 秒）`);
    timed(maxLag < 0.5 && minLag > -0.1, `播放头应贴住最新画面：落后最多 ${maxLag.toFixed(3)}s，超前最多 ${(-minLag).toFixed(3)}s`);
    timed(maxQueue < 30, `不应积压：队列最多 ${maxQueue}`);
    // 帧是匀着来的（每秒不到 60 帧）：页面自己数的「画得下的」应当差不多就是收到的。
    const got = s.framesIn - first.framesIn, fit = s.fit - first.fit;
    check(fit <= got + 1, `「画得下的」不会比收到的多：收到 ${got}，画得下 ${fit}`);
    if (fps < 60) timed(fit >= got * 0.9, `帧匀着来时「画得下的」应接近收到的：收到 ${got}，画得下 ${fit}`);
    return `${s.decoder} ${s.width}x${s.height}@${fps}：${seconds}s 内共上屏 ${s.framesShown - first.framesShown} 帧（收到 ${got}，画得下 ${fit}），收 ${inRate.toFixed(1)}fps / 上屏 ${shownRate.toFixed(1)}fps，播放头最多落后 ${(maxLag * 1000).toFixed(0)}ms，队列最多 ${maxQueue}` +
      (expectDecoder === 'mse' ? `，跳帧追赶 ${s.seeks} 次` : '') + lossNote + (crowd ? `；这几秒机器上${crowd.text}` : '');
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 声音通路：服务端送 440Hz 正弦（PCM16，20ms 一包）。浏览器要先有一次用户手势才允许出声；
 * 出声后从分析节点读回波形，核对频率、幅度、以及包与包之间是否无缝衔接。
 */
async function audio({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--tone', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`, AUDIO_TAP);
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
    await sleep(1500);
    const blocked = await stats(page);
    const gated = blocked.audio !== 'running';
    if (gated) {
      check(blocked.audioPlayed === 0, `没有用户手势时不应排播任何音频，实际排了 ${blocked.audioPlayed} 包`);
      check(blocked.status.includes('开启声音'), `状态栏应提示点一下开启声音：${blocked.status}`);
    }
    const center = at(0.5, 0.5);
    await page.mouse('mousePressed', center.x, center.y, 1);
    await page.mouse('mouseReleased', center.x, center.y, 0);
    await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioPlayed > 25', { timeout: 6000, what: '点击后开始出声' });
    await sleep(1500);
    const playing = await stats(page);
    const wave = await page.eval('window.__audioWave()');
    await sleep(3000);
    const later = await stats(page);
    check(wave, '应能从分析节点读到波形');
    check(Math.abs(wave.hz - 440) <= 12, `频率应为 440Hz，读回 ${wave.hz.toFixed(1)}Hz`);
    check(wave.peak > 0.2 && wave.peak < 0.3, `幅度应约 0.25，读回 ${wave.peak.toFixed(3)}`);
    // 440Hz、幅度 0.25 的正弦相邻采样最多相差约 0.016；包之间有缝或重叠会出现远大于此的跳变。
    check(wave.maxStep < 0.03, `包与包应无缝衔接：相邻采样最大跳变 ${wave.maxStep.toFixed(4)}`);
    const rate = (later.audioPlayed - playing.audioPlayed) / 3;
    check(rate > 45 && rate < 55, `应以每秒 50 包排播，实际 ${rate.toFixed(1)}`);
    check(later.audioAhead > 0 && later.audioAhead < 0.3, `排播余量应稳定在很小的正值，实际 ${later.audioAhead.toFixed(3)}s`);
    check(!later.status.includes('开启声音'), `出声后不应再提示：${later.status}`);
    check(later.errors.length === 0, `不应报错：${JSON.stringify(later.errors)}`);
    return `${gated ? '无手势时静音并提示；' : '（本浏览器未强制手势）'}点击后出声：读回 ${wave.hz.toFixed(1)}Hz、幅度 ${wave.peak.toFixed(3)}、` +
      `相邻采样最大跳变 ${wave.maxStep.toFixed(4)}（无缝），每秒 ${rate.toFixed(1)} 包，排播余量 ${(later.audioAhead * 1000).toFixed(0)}ms`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 两路声音同时来（音乐一路、提示音一路，采样率和声道数都不一样）：各排各的时间线，谁也不断。
 * 排在一条时间线上的话，两路串着放，排到半秒以外的被丢掉——丢包数会一直涨、每秒排不满 100 包。
 */
async function audioTwoLanes({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--tone', '--second-tone', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`, AUDIO_TAP);
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
    const center = at(0.5, 0.5);
    await page.mouse('mousePressed', center.x, center.y, 1);
    await page.mouse('mouseReleased', center.x, center.y, 0);
    await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioPlayed > 50', { timeout: 6000, what: '点击后开始出声' });
    await sleep(1500);
    const playing = await stats(page);
    await sleep(3000);
    const later = await stats(page);
    const rate = (later.audioPlayed - playing.audioPlayed) / 3;
    const skipped = later.audioSkipped - playing.audioSkipped;
    check(rate > 90 && rate < 110, `两路各每秒 50 包，应每秒排 100 包，实际 ${rate.toFixed(1)}`);
    check(skipped === 0, `稳定之后不应再丢声音包，3 秒里丢了 ${skipped} 包`);
    check(later.audioAhead > 0 && later.audioAhead < 0.3, `排播余量应稳定在很小的正值，实际 ${later.audioAhead.toFixed(3)}s`);
    // 两个音都在：440Hz（第一路）和 1320Hz（第二路）那两格明显高出旁边的格。
    const spectrum = await page.eval(`(() => {
      const analyser = window.__audioTap;
      if (!analyser) return null;
      const bins = new Float32Array(analyser.frequencyBinCount);
      analyser.getFloatFrequencyData(bins);
      const hz = analyser.context.sampleRate / analyser.fftSize;
      const level = (f) => { const i = Math.round(f / hz); return Math.max(bins[i - 1], bins[i], bins[i + 1]); };
      return { tone: level(440), second: level(1320), between: level(880), far: level(3000) };
    })()`);
    check(spectrum, '应能从分析节点读到频谱');
    check(spectrum.tone - spectrum.between > 20, `440Hz 应明显高出旁边：${spectrum.tone.toFixed(1)} dB 对 ${spectrum.between.toFixed(1)} dB`);
    check(spectrum.second - spectrum.far > 20, `1320Hz 应明显高出旁边：${spectrum.second.toFixed(1)} dB 对 ${spectrum.far.toFixed(1)} dB`);
    check(later.errors.length === 0, `不应报错：${JSON.stringify(later.errors)}`);
    return `两路同时出声：每秒排 ${rate.toFixed(1)} 包、3 秒里丢 ${skipped} 包、排播余量 ${(later.audioAhead * 1000).toFixed(0)}ms；` +
      `440Hz ${spectrum.tone.toFixed(0)} dB、1320Hz ${spectrum.second.toFixed(0)} dB（旁边 ${spectrum.between.toFixed(0)} / ${spectrum.far.toFixed(0)} dB）`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 声音是一批一批来的（真手机的媒体声音：约 0.4 秒一批、一批十几包一起到），而且下一批有时晚到。
 * 页面给每一路留的余量开头只有 40 毫秒：下一批晚到得比它多，这一路就放空、断一下。放空过的那一路要自己
 * 加余量，加够了就不再断；成批来的那一路排得远是常态，不能因此丢它的包；均匀来的那一路（提示音）不受连累。
 *
 * 摆法：第一路测试音每 20 包（0.4 秒）一批，开头 7 秒批批准点，之后每四批里有一批晚 150 毫秒；
 * 第二路照常每 20 毫秒一包。
 */
async function audioBatched({ bin, clip, chrome }) {
  const server = await startServer(bin, [
    '--h264', clip, '--loop', '--tone', '--tone-bursts', '20', '--tone-late', '150', '--tone-late-after', '7',
    '--second-tone', '--port', '0', '--bind', '127.0.0.1',
  ]);
  const launched = Date.now();
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`, AUDIO_TAP);
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
    const center = at(0.5, 0.5);
    await page.mouse('mousePressed', center.x, center.y, 1);
    await page.mouse('mouseReleased', center.x, center.y, 0);
    await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioPlayed > 100', { timeout: 6000, what: '点击后开始出声' });
    // 批批准点的这一段：不该断；成批来的那一路这时就该认出来了（不等它放空过）。
    const early = await stats(page);
    check(typeof early.audioGaps === 'number' && early.audioRoom && early.audioBatched,
      `页面应报声音放空过几次、各路留了多少余量、哪几路是成批来的：${JSON.stringify({ gaps: early.audioGaps, room: early.audioRoom, batched: early.audioBatched })}`);
    check(Date.now() - launched < 6500, `这一步应赶在开始晚到之前（服务端起来 7 秒后）：已经过了 ${Date.now() - launched} 毫秒`);
    check(Object.keys(early.audioBatched).length === 1, `成批来的应只认出第一路：${JSON.stringify(early.audioBatched)}`);
    check(early.audioGaps === 0, `批批准点的时候不应放空：${early.audioGaps} 次`);
    // 开始有晚到的批：等页面给这一路加上余量（最迟的一批在服务端起来之后 7–8.6 秒之间），再看 6 秒。
    await sleep(Math.max(0, 10000 - (Date.now() - launched)));
    const settled = await stats(page);
    await sleep(6000);
    const later = await stats(page);
    const rooms = Object.values(later.audioRoom), most = Math.max(0.04, ...rooms);
    const gaps = later.audioGaps - settled.audioGaps, skipped = later.audioSkipped - early.audioSkipped;
    const rate = (later.audioPlayed - settled.audioPlayed) / 6;
    check(settled.audioGaps >= 1, `晚到的那一批应让这一路放空过一次（不然这条用例没摆出要验的情形）：放空 ${settled.audioGaps} 次`);
    check(most > 0.04 && most <= 0.32, `放空过的那一路应加了余量、不超过 320 毫秒：${JSON.stringify(later.audioRoom)}`);
    check(rooms.length === 2 && Math.min(...rooms) === 0.04, `只有放空过的那一路加余量，均匀来的那一路还是 40 毫秒：${JSON.stringify(later.audioRoom)}`);
    check(gaps === 0, `余量加够之后不应再断：后 6 秒里又放空 ${gaps} 次（余量 ${JSON.stringify(later.audioRoom)}）`);
    check(skipped === 0, `成批来的那一路排得远是常态，不应丢它的包：出声之后丢了 ${skipped} 包`);
    check(rate > 90 && rate < 110, `两路各每秒 50 包，应每秒排 100 包，实际 ${rate.toFixed(1)}`);
    check(later.audioAhead < most + 0.75, `成批来的那一路应排在「余量 + 四分之三秒」以内：${later.audioAhead.toFixed(3)}s`);
    check(later.errors.length === 0, `不应报错：${JSON.stringify(later.errors)}`);
    return `成批来、有时晚到的声音：准点时不断；晚到一批放空 ${settled.audioGaps} 次后余量加到 ${(most * 1000).toFixed(0)}ms，之后 6 秒不断，` +
      `全程不丢，每秒排 ${rate.toFixed(1)} 包`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 真手机的媒体声音走「高质量的那一路」，成批来，手机自己是按接收端有 1 秒缓冲发的。页面给这一路起排时就留
 * 200 毫秒：从 40 毫秒起的话，每次打开页面头一回放歌都要先断一下才加够。
 *
 * 摆法：测试音标成那一路，每 20 包一批，一批里的包前后散在 25 毫秒里（真手机就是这样，不是一口气到齐），
 * 从头起每四批里有一批晚 100 毫秒。8 秒里一次都不该放空、一包不丢，页面认得出这一路是成批来的。
 * （同样的声音标成主声音那一路，40 毫秒的余量挡不住晚 100 毫秒的批，会放空——对照着验这条用例摆对了。）
 */
async function audioMediaLane({ bin, clip, chrome }) {
  const run = async (extra) => {
    const server = await startServer(bin, [
      '--h264', clip, '--loop', '--tone', '--tone-bursts', '20', '--tone-burst-spread', '25', '--tone-late', '100', ...extra,
      '--port', '0', '--bind', '127.0.0.1',
    ]);
    let page;
    try {
      page = await openPage(chrome, `http://127.0.0.1:${server.port}/`, AUDIO_TAP);
      await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
      const center = at(0.5, 0.5);
      await page.mouse('mousePressed', center.x, center.y, 1);
      await page.mouse('mouseReleased', center.x, center.y, 0);
      await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioPlayed > 40', { timeout: 6000, what: '点击后开始出声' });
      // 点之前来的包是按规矩丢的（没有手势不排）：丢包从出声之后算。
      const started = await stats(page);
      await sleep(8000);
      const after = await stats(page);
      return { ...after, skippedSinceSound: after.audioSkipped - started.audioSkipped, playedSinceSound: after.audioPlayed - started.audioPlayed };
    } finally {
      if (page) await page.close();
      await server.stop();
    }
  };
  const media = await run(['--tone-media']);
  check(media.audioRoom['2'] === 0.2, `高质量的那一路的余量应是 200 毫秒：${JSON.stringify(media.audioRoom)}`);
  check(media.audioGaps === 0, `高质量的那一路起排就留了 200 毫秒，晚 100 毫秒的批不该让它放空：放空 ${media.audioGaps} 次（余量 ${JSON.stringify(media.audioRoom)}）`);
  check(media.skippedSinceSound === 0, `出声之后不应丢包：丢了 ${media.skippedSinceSound} 包`);
  check(media.playedSinceSound > 350, `8 秒里应排了近四百包：${media.playedSinceSound}`);
  check(Object.keys(media.audioBatched).join() === '2', `成批来的应认出是第 2 路：${JSON.stringify(media.audioBatched)}`);
  check(media.errors.length === 0, `不应报错：${JSON.stringify(media.errors)}`);
  const main = await run([]);
  check(main.audioGaps >= 1, `对照：同样的声音走主声音那一路（余量从 40 毫秒起）应放空过（不然这条用例没摆出要验的情形）：放空 ${main.audioGaps} 次`);
  return `高质量的那一路：每四批晚 100 毫秒的一批，8 秒里放空 ${media.audioGaps} 次、丢 ${media.skippedSinceSound} 包、排了 ${media.playedSinceSound} 包；` +
    `对照（主声音那一路）放空 ${main.audioGaps} 次、余量加到 ${(Math.max(0.04, ...Object.values(main.audioRoom)) * 1000).toFixed(0)}ms`;
}

/**
 * 余量加上去之后：换一条连接不算放空（断线重连不是余量不够），过一阵没再离放空近过，重新起排的时候降得回来。
 * 早先每条新连接上的头一包都被当成「刚放空」，一次短的断线就给这一路永久加 80 毫秒，加了也不再降。
 *
 * 摆法：页面经一条夹在中间的线连服务端。第一段的服务端每四批（1.6 秒）里有一批晚 260 毫秒。放空一次之后这一路
 * 的进度就晚了那么多，同样晚的批不会再让它放空；重新起排（换连接）之后进度从「现在 + 余量」重来，晚到的批
 * 又会让它放空一次、余量再加一档。所以：头一次放空（余量 120 毫秒）→ 掐线重连，再放空一次（200）→ 再掐线
 * 重连，再放空一次（280）。每一段里放空的次数正好加一：重连的那一下自己不算。
 * 然后换成每四批晚 200 毫秒的服务端（页面自己重连）：不算放空，余量不动（离上次加还不到 15 秒）。这样放
 * 16 秒——余量 280、批晚 200，没放空，但离放空只剩 80 毫秒。再换成批批准点的服务端（又是一次重新起排）：
 * 余量**不降**（刚放完的那一段离放空太近，降一档就挡不住了）。准点地放 16 秒之后掐线重连：这一回余量降一档
 * 到 200 毫秒，之后不断。
 *
 * 「离放空只剩 80 毫秒」那 16 秒对机器的负载敏感：批再多晚 80 毫秒就真放空了，这条会红在「这 16 秒里不该放空」。
 */
async function audioReconnect({ bin, clip, chrome }) {
  const tone = ['--h264', clip, '--loop', '--tone', '--tone-bursts', '20', '--bind', '127.0.0.1'];
  let server = await startServer(bin, [...tone, '--tone-late', '260', '--port', '0']);
  const port = server.port;
  const line = await startLineInTheMiddle(port);
  const most = (s) => Math.max(0.04, ...Object.values(s.audioRoom));
  const near = (a, b) => Math.abs(a - b) < 0.001;
  // 这条用例里的每一次换连接都要是「前一条连接排下的声音早放完了」的那一种：对面的口先关 1 秒，页面头两次紧着
  // 试的（0.3、0.8 秒）连不上，1.2–1.8 秒才连回来。连得快、排下的还没放完的那一种由 audio-quick-reconnect 验。
  const away = async (leave) => {
    line.refuse(true);
    const left = Date.now();
    await leave();
    await sleep(Math.max(0, 1000 - (Date.now() - left)));
    line.refuse(false);
  };
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${line.port}/`, AUDIO_TAP);
    await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
    const center = at(0.5, 0.5);
    await page.mouse('mousePressed', center.x, center.y, 1);
    await page.mouse('mouseReleased', center.x, center.y, 0);
    await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioGaps >= 1', { timeout: 12000, what: '晚到的那一批让这一路放空' });
    // 再看两批晚到的（3.5 秒）：进度已经晚了，不该再放空。
    await sleep(3500);
    let before = await stats(page);
    check(before.audioGaps === 1 && near(most(before), 0.12), `头一段应只放空一次、余量 120 毫秒：${before.audioGaps} 次，${JSON.stringify(before.audioRoom)}`);
    for (const room of [0.2, 0.28]) {
      await away(async () => line.cut());
      await page.waitFor(`window.__castlink.stats().connects > ${before.connects} && window.__castlink.stats().audioGaps > ${before.audioGaps}`, { timeout: 12000, what: `掐线重连之后晚到的批又让这一路放空（余量该加到 ${room * 1000} 毫秒）` });
      await sleep(3500);
      const now = await stats(page);
      check(now.audioGaps === before.audioGaps + 1, `这一段里放空应正好多一次（晚到的那一批），重连的那一下不算：${before.audioGaps} → ${now.audioGaps} 次`);
      check(near(most(now), room), `余量应加到 ${room * 1000} 毫秒：${JSON.stringify(now.audioRoom)}`);
      before = now;
    }
    const raised = before;

    // 换一个服务端（页面自己重连）、等它重新出声：这是一次重新起排，不算放空。
    const swap = async (extra, what) => {
      const from = await stats(page);
      await away(async () => {
        await server.stop();
        server = await startServer(bin, [...tone, ...extra, '--port', String(port)]);
      });
      await page.waitFor(`window.__castlink.stats().connects > ${from.connects} && window.__castlink.stats().ws === 1 && window.__castlink.stats().audioPlayed > ${from.audioPlayed} + 50`, { timeout: 15000, what: `${what}：换了服务端之后重新出声` });
      const rejoined = await stats(page);
      check(rejoined.audioGaps === raised.audioGaps, `${what}：换了一条连接不该算放空：${raised.audioGaps} → ${rejoined.audioGaps} 次`);
      return rejoined;
    };
    // 连着放 16 秒：不放空、不动余量、不重连。
    const play = async (from, what) => {
      await sleep(16000);
      const played = await stats(page);
      check(played.audioGaps === raised.audioGaps, `${what}：这 16 秒里不该放空：${raised.audioGaps} → ${played.audioGaps} 次`);
      check(most(played) === most(from), `${what}：连着放的中间不动余量：${most(from)} → ${most(played)}`);
      check(played.connects === from.connects, `${what}：这 16 秒里不该重连：${from.connects} → ${played.connects}`);
      return played;
    };
    // 一、每四批晚 200 毫秒的服务端（开头 4 秒不晚：等页面重连之后稳下来）。
    const tight = await swap(['--tone-late', '200', '--tone-late-after', '4'], '批晚 200 毫秒的那一段');
    check(most(tight) === most(raised), `离上次加余量还不到 15 秒，重新起排时不该动它：${most(raised)} → ${most(tight)}`);
    await play(tight, '批晚 200 毫秒的那一段');
    // 二、批批准点的服务端。换过去是一次重新起排，离上次动余量也早过了 15 秒，但刚放完的那一段离放空只剩 80 毫秒。
    const calm = await swap([], '批批准点的那一段');
    check(most(calm) === most(raised), `刚放完的那一段离放空只剩 80 毫秒：重新起排时余量不该降：${most(raised)} → ${most(calm)}`);
    const played = await play(calm, '批批准点的那一段');
    // 三、掐线重连：刚放完的那一段离放空很远。
    await away(async () => line.cut());
    await page.waitFor(`window.__castlink.stats().connects > ${played.connects} && window.__castlink.stats().audioPlayed > ${played.audioPlayed} + 50`, { timeout: 10000, what: '掐线之后重新出声' });
    const lowered = await stats(page);
    check(lowered.audioGaps === raised.audioGaps, `掐线重连不该算放空：${raised.audioGaps} → ${lowered.audioGaps} 次`);
    check(near(most(lowered), most(raised) - 0.08), `刚放完的那一段离放空很远：重新起排时余量应降一档：${most(raised)} → ${most(lowered)}`);
    await sleep(3000);
    const after = await stats(page);
    check(after.audioGaps === raised.audioGaps, `降了一档之后批批准点，不该放空：${raised.audioGaps} → ${after.audioGaps} 次`);
    check(after.errors.length === 0, `不应报错：${JSON.stringify(after.errors)}`);
    return `晚到的批放空 ${raised.audioGaps} 次（每次重新起排各一次）、余量加到 ${(most(raised) * 1000).toFixed(0)}ms；换连接 ${after.connects - 1} 次都不算放空；` +
      `离放空只剩 80ms 的那一段之后余量不降，准点的那一段之后降到 ${(most(lowered) * 1000).toFixed(0)}ms，之后不断`;
  } finally {
    if (page) await page.close();
    await line.stop();
    await server.stop();
  }
}

/**
 * 换连接连得快的时候（好好连着的掉了，0.3 秒左右就连回来），前一条连接排下的声音还没放完。新来的接在它后面
 * 排；可要是剩的不够一档余量，就补足到一档——不然余量只剩那一点，下一次晚到就放空。
 *
 * 摆法：高质量的那一路（余量 200 毫秒），每 20 包一批（0.4 秒的声音），每四批里有一批晚 100 毫秒；页面经一条
 * 夹在中间的线连服务端。平时准点的批到的时候还剩 200 毫秒，晚的那一批到的时候还剩 100 毫秒，一批排进去之后
 * 最远排到 600 毫秒。认出晚的那一批，数到下一个晚批前面的那一批，它一到就掐线：页面 0.3 秒左右连回来，接着到的
 * 正是晚的那一批，前一条连接排下的这时还剩约 100 毫秒——不够一档。补足的话这一批从「现在 + 200 毫秒」排起，
 * 往后每一批到的时候都比掐线之前多剩 100 毫秒，最远排到 700 毫秒；不补就和掐线之前一样。量的是页面报的
 * 「排到多远」在掐线前后各一轮里见到的最大值。
 *
 * 页面要是连回来得太慢、没赶上那一批晚的（前一条排下的放完了，是另一种情形），这一遍不算，重摆一次。
 */
async function audioQuickReconnect({ bin, clip, chrome }) {
  const server = await startServer(bin, [
    '--h264', clip, '--loop', '--tone', '--tone-media', '--tone-bursts', '20', '--tone-late', '100', '--port', '0', '--bind', '127.0.0.1',
  ]);
  const line = await startLineInTheMiddle(server.port);
  const sample = (page) => page.eval('(function(){ var s = window.__castlink.stats(); return [s.audioPlayed, s.audioAhead, s.connects, s.audioGaps]; })()');
  // 一遍：返回 null 是没摆成（连回来太慢），否则是掐线前后「排到多远」的最大值。
  const attempt = async () => {
    const page = await openPage(chrome, `http://127.0.0.1:${line.port}/`, AUDIO_TAP);
    try {
      await page.waitFor('window.__castlink && window.__castlink.stats().haveVideo', { timeout: 10000, what: '出画面' });
      const center = at(0.5, 0.5);
      await page.mouse('mousePressed', center.x, center.y, 1);
      await page.mouse('mouseReleased', center.x, center.y, 0);
      await page.waitFor('window.__castlink.stats().audio === "running" && window.__castlink.stats().audioPlayed > 40', { timeout: 6000, what: '点击后开始出声' });
      // 连够 5 秒才算好好连着（掉了才会紧着试），顺带等排播稳下来。
      await sleep(5500);
      // 一批到了：排进去的包数在安静了 0.2 秒以上之后头一次变多（批与批至少隔 0.3 秒；一批分两次看到也只算一次）。
      let [played] = await sample(page);
      let lastBatch = 0, sinceLate = -1, farBefore = 0, cutAt = 0;
      const deadline = Date.now() + 8000;
      while (!cutAt && Date.now() < deadline) {
        const [now, ahead] = await sample(page);
        const when = Date.now();
        if (now > played && when - lastBatch >= 200) {
          const gap = lastBatch ? when - lastBatch : 0;
          if (gap >= 455 && gap <= 620) sinceLate = 0;
          else if (sinceLate >= 0) sinceLate += 1;
          lastBatch = when;
          // 晚批之后的第三批：下一批就是晚的，掐。
          if (sinceLate === 3) { line.cut(); cutAt = when; }
        }
        if (sinceLate >= 0) farBefore = Math.max(farBefore, ahead);
        played = now;
        if (!cutAt) await sleep(12);
      }
      check(cutAt > 0, '8 秒里没认出「晚的那一批」（批与批之间隔 0.5 秒左右的那一下）');
      const before = await sample(page);
      let farAfter = 0, firstBatchAfter = 0, reconnectedAfter = 0, gaps = before[3];
      played = before[0];
      while (Date.now() - cutAt < 3200) {
        const [now, ahead, connects, gapsNow] = await sample(page);
        const when = Date.now();
        if (!reconnectedAfter && connects > before[2]) reconnectedAfter = when - cutAt;
        if (now > played && !firstBatchAfter) firstBatchAfter = when - cutAt;
        if (firstBatchAfter) farAfter = Math.max(farAfter, ahead);
        played = now; gaps = gapsNow;
        await sleep(12);
      }
      const s = await stats(page);
      check(s.errors.length === 0, `不应报错：${JSON.stringify(s.errors)}`);
      // 晚的那一批该在掐线之后 0.5 秒左右到；到得更晚说明页面没赶上它，前一条连接排下的已经放完了。
      if (!firstBatchAfter || firstBatchAfter > 640) return null;
      return { farBefore, farAfter, firstBatchAfter, reconnectedAfter, gaps: gaps - before[3], room: s.audioRoom['2'] };
    } finally {
      await page.close();
    }
  };
  try {
    let got = null, tries = 0;
    while (!got && tries < 3) { tries += 1; got = await attempt(); }
    check(got !== null, '摆了 3 遍，页面每一遍都没赶上掐线之后晚到的那一批（连回来用了 0.5 秒以上）');
    const ms = (seconds) => `${Math.round(seconds * 1000)}ms`;
    check(got.room === 0.2, `高质量的那一路的余量应是 200 毫秒：${got.room}`);
    check(got.gaps === 0, `换连接、补足余量都不算放空：多了 ${got.gaps} 次`);
    check(got.farBefore > 0.5 && got.farBefore < 0.66, `掐线之前最远应排到 600 毫秒左右（不然这条用例没摆对）：${ms(got.farBefore)}`);
    check(got.farAfter >= got.farBefore + 0.06, `连回来的时候前一条连接排下的只剩约 100 毫秒，应补足到 200 毫秒——之后最远应比掐线之前多排 100 毫秒左右：${ms(got.farBefore)} → ${ms(got.farAfter)}`);
    return `高质量的那一路：掐线后 ${got.reconnectedAfter}ms 连回来，${got.firstBatchAfter}ms 时晚的那一批到；余量补足，最远排到 ${ms(got.farBefore)} → ${ms(got.farAfter)}，没放空（摆了 ${tries} 遍）`;
  } finally {
    await line.stop();
    await server.stop();
  }
}

/** 同一路码流，两个浏览器各走一条解码路径。 */
async function twoViewers({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const pages = [];
  try {
    pages.push(await openPage(chrome, `http://127.0.0.1:${server.port}/?decoder=webcodecs`));
    pages.push(await openPage(chrome, `http://127.0.0.1:${server.port}/?decoder=mse`));
    for (const page of pages) {
      await page.waitFor('window.__castlink && window.__probe.seen.length > 30', { timeout: 12000, what: '两个观众都持续出画面' });
    }
    const [wc, mse] = await Promise.all(pages.map(stats));
    check(wc.decoder === 'webcodecs' && mse.decoder === 'mse', `应一个 webcodecs 一个 mse：${wc.decoder}/${mse.decoder}`);
    check(wc.errors.length === 0 && mse.errors.length === 0, `都不应报错：${JSON.stringify([wc.errors, mse.errors])}`);
    // 两个页面各自向服务端自报播放情况（车机浏览器接不了调试器，手机这头靠这个知道对面在不在放）。
    const playing = () => [...server.viewers.values()].filter((r) => r.framesShown > 30);
    try { await waitUntil(() => playing().length === 2, '服务端收到两个观众的播放自报', 8000); }
    catch (error) { throw new CheckFailed(`${error.message}；服务端目前收到的：${JSON.stringify([...server.viewers.values()])}`); }
    const reports = playing().sort((a, b) => a.decoder.localeCompare(b.decoder));
    check(reports.map((r) => r.decoder).join() === 'mse,webcodecs', `自报的解码路径应一个 mse 一个 webcodecs：${JSON.stringify(reports)}`);
    for (const r of reports) {
      check(/^avc1\.[0-9A-Fa-f]{6}$/.test(r.codec), `自报的编码串应形如 avc1.xxxxxx：${r.codec}`);
      check(r.width === W && r.height === H, `自报的画面尺寸应为 ${W}x${H}：${r.width}x${r.height}`);
      check(r.secure === true && r.errors === 0 && r.framesIn >= r.framesShown - 1, `自报内容不对：${JSON.stringify(r)}`);
    }
    return `同时在线：webcodecs 上屏 ${wc.framesShown} 帧，mse 上屏 ${mse.framesShown} 帧；服务端收到两份播放自报（${reports.map((r) => `${r.decoder} ${r.codec} ${r.framesShown} 帧`).join('，')}）`;
  } finally {
    for (const page of pages) await page.close();
    await server.stop();
  }
}

/**
 * 投屏收场时页面说得出是怎么收场的，而不是回到「正在连接手机」干等。收场 = 服务收到 SIGTERM 把这次投屏
 * 好好收掉（手机上点停止、或者这一次没能开始，走的是同一段收尾）：
 * - 出过画面之后收场：页面收到「已停止」，卡片说投屏已停止；
 * - 一帧画面都没出过就收场（这里是从标准输入读码流、而标准输入一直没有东西来——和手机那边车载界面一直
 *   没起来是一个样子）：页面收到「没能开始」，卡片说这一次没能开始。
 * 之后手机再开始一次（服务重新起来），页面自己接上，不再照上一次的收场说。
 */
async function endOfCast({ bin, clip, chrome }) {
  const results = [];
  for (const [input, stdin, expected, what] of [
    [['--h264', clip, '--loop'], 'ignore', 'stopped', '出过画面之后收场'],
    [['--h264', '-'], 'pipe', 'not-started', '一帧画面都没出过就收场'],
  ]) {
    let server = await startServer(bin, [...input, '--port', '0', '--bind', '127.0.0.1'], FPS, stdin);
    const port = server.port;
    let page;
    try {
      page = await openPage(chrome, `http://127.0.0.1:${port}/`);
      if (expected === 'stopped') {
        await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: `${what}：先出画面` });
      } else {
        await page.waitFor('window.__castlink && window.__castlink.stats().ws === 1', { timeout: 10000, what: `${what}：先连上` });
        await sleep(800);
        const waiting = await stats(page);
        check(!waiting.haveVideo && waiting.card.length > 0, `${what}：连上之后应当在等画面：${JSON.stringify(waiting)}`);
      }
      const stopping = server.stop();
      await page.waitFor(`window.__castlink.stats().end === '${expected}'`, { timeout: 8000, what: `${what}：页面收到收场（${expected}）` });
      await stopping;
      await page.waitFor('window.__castlink.stats().ws !== 1', { timeout: 5000, what: `${what}：连接随后断开` });
      const ended = await stats(page);
      await page.screenshot(join(out, `end-of-cast-${expected}.png`));
      check(ended.card.length > 0, `${what}：收场之后应当有一张卡片说明：${JSON.stringify(ended)}`);
      check(!/正在连接手机|Connecting to your phone|等待画面|waiting for the picture/i.test(ended.card), `${what}：收场之后不该还写着在等：${ended.card}`);
      if (expected === 'stopped') check(ended.haveVideo, '那一次应当出过画面');
      else check(!ended.haveVideo, '没有东西来的那一次不该出过画面');
      check(ended.errors.length === 0, `${what}：不应报错：${JSON.stringify(ended.errors)}`);
      // 手机再开始一次：页面自己接上，卡片不再照上一次的收场说。
      server = await startServer(bin, ['--h264', clip, '--loop', '--port', String(port), '--bind', '127.0.0.1']);
      await page.waitFor('window.__castlink.stats().ws === 1 && window.__castlink.stats().end === ""', { timeout: 10000, what: `${what}：再开始之后页面自己接上` });
      await page.waitFor('window.__castlink.stats().card === ""', { timeout: 10000, what: `${what}：再开始之后出画面、卡片收起` });
      results.push(`${what} → ${expected}「${ended.card}」`);
    } finally {
      if (page) await page.close();
      await server.stop();
    }
  }

  // 中途重连过的那一种：出过画面，手机那头没来得及告别就没了（掉网时就是这样），页面自己重连；连回来的是一条
  // 新的会话，它一帧没出就收场，手机按这条会话说「没出过画面」。可这一页前面放过——卡片该说「已停止」，
  // 不该对着看过画面的人说「本次投屏未能开始」。之后真的一帧没出就收场的那一次，才说「没能开始」。
  {
    let server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
    const port = server.port;
    const idle = () => startServer(bin, ['--h264', '-', '--port', String(port), '--bind', '127.0.0.1'], FPS, 'pipe');
    let page;
    try {
      page = await openPage(chrome, `http://127.0.0.1:${port}/`);
      await page.waitFor('window.__castlink && window.__probe.seen.length > 15', { timeout: 10000, what: '重连过的那一种：先出画面' });
      // 不告别就没了。
      await new Promise((done) => { server.child.once('exit', done); server.child.kill('SIGKILL'); });
      await page.waitFor('window.__castlink.stats().ws !== 1', { timeout: 5000, what: '重连过的那一种：连接断了' });
      check((await stats(page)).end === '', '没有告别就断的：页面不该以为收场了');
      server = await idle();
      await page.waitFor('window.__castlink.stats().ws === 1', { timeout: 10000, what: '重连过的那一种：页面自己连回来' });
      await sleep(500);
      let stopping = server.stop();
      await page.waitFor('window.__castlink.stats().end !== ""', { timeout: 8000, what: '重连过的那一种：页面收到收场' });
      await stopping;
      const ended = await stats(page);
      await page.screenshot(join(out, 'end-of-cast-after-reconnect.png'));
      check(ended.end === 'stopped', `这一页放过画面：新的会话一帧没出就收场，也该照「已停止」说，实际 ${ended.end}`);
      check(/投屏已停止|Casting stopped/.test(ended.card) && !/未能开始|didn’t start/.test(ended.card), `卡片应是「投屏已停止」：${ended.card}`);
      // 下一次真的一帧没出就收场：这回是「没能开始」（上一次收场之后没再放过画面）。
      server = await idle();
      await page.waitFor('window.__castlink.stats().ws === 1 && window.__castlink.stats().end === ""', { timeout: 10000, what: '再来一次：页面接上' });
      await sleep(500);
      stopping = server.stop();
      await page.waitFor('window.__castlink.stats().end === "not-started"', { timeout: 8000, what: '再来一次、一帧没出就收场：该说「没能开始」' });
      await stopping;
      results.push(`出过画面、没告别就断、重连上的新会话一帧没出就收场 → 「${ended.card}」，下一次一帧没出就收场 → 没能开始`);
    } finally {
      if (page) await page.close();
      await server.stop();
    }
  }
  return `${results.join('；')}；再开始之后都自己接上`;
}

/** 安全：别的网站上的网页不能偷连本服务的 WebSocket（浏览器会带它自己的 Origin）。 */
// 跟屏出流（按该听的那位观众窗口屏幕像素出流）在真浏览器里的端到端验证。服务端是 `serve --demo --follow-screen`：接收端只听
// 最先连上的那位观众的，它的窗口是多少屏幕像素就报多少；这个命令照 App 里控制器的做法按报上来的像素重新开始一趟
// （真的控制器还会先把像素规整成手机画得了的，那一段不在这里）。
// 核对：地址带 follow=0 的观众先到、怎么等都不换；该听的那位一连上就换，页面先说「正在按此屏幕调整画面」、自己
// 连回来，画面正好是窗口那么多像素、一比一摆满；窗口变了要过 2.5 秒、离上一次还得够 10 秒才换；之后服务端
// 好好停掉，页面说的是「投屏已停止」而不是「正在调整」。
const CARD_LOG = `(function(){
  window.__cards = [];
  setInterval(function(){
    var s = window.__castlink && window.__castlink.stats(); if (!s || !s.card) return;
    if (window.__cards[window.__cards.length - 1] !== s.card) window.__cards.push(s.card);
  }, 20);
})();`;

async function followScreen({ bin, chrome }) {
  const server = await startServer(bin, ['--demo', '--size', '1920x1080', '--follow-screen', '--port', '0', '--bind', '127.0.0.1'], 30);
  const base = `http://127.0.0.1:${server.port}/`;
  const ADJUSTING = ['Adjusting the picture to this screen', '正在按此屏幕调整画面'], STOPPED = ['Casting stopped', '投屏已停止'];
  const LOST = ['Connection lost. Reconnecting.', '连接中断，正在重新连接'];
  const viewport = (page, w, h) => page.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: false });
  // 等到这一页的画面是 w×h、没有卡片、还在走。
  const showing = async (page, w, h, what, timeout = 15000) => {
    await page.waitFor(`(function(){ var s = window.__castlink && window.__castlink.stats(); return !!s && s.ws === 1 && s.width === ${w} && s.height === ${h} && s.card === ''; })()`,
      { timeout, what: `${what}：画面应是 ${w}x${h}、没有卡片` });
    const before = (await stats(page)).framesShown;
    await page.waitFor(`window.__castlink.stats().framesShown >= ${before + 5}`, { timeout: 5000, what: `${what}：画面在走` });
    return stats(page);
  };
  const restartedTo = (index, w, h) => {
    const r = server.restarts[index];
    check(r.width === w && r.height === h, `第 ${index + 1} 次重新开始应按 ${w}x${h}，实际 ${r.width}x${r.height}`);
  };
  let lead, watcher, alone, gone;
  try {
    // 只是来看的先到（窗口 800×480）：不由它定，等过 2.5 秒也不换。
    watcher = await chrome.newPage();
    await viewport(watcher, 800, 480);
    await watcher.goto(base + '?follow=0');
    let w = await showing(watcher, 1920, 1080, '来看的观众（follow=0）先到', 20000);
    check(w.follows === false && w.placed === 'fit', `来看的那一页：${JSON.stringify({ follows: w.follows, placed: w.placed })}`);
    await sleep(3500);
    check(server.restarts.length === 0, `来看的观众不该让画面换尺寸：${JSON.stringify(server.restarts)}`);

    // 该听的那位（窗口 1280×720）：一连上就换，不等。
    lead = await chrome.newPage();
    await lead.send('Page.addScriptToEvaluateOnNewDocument', { source: CARD_LOG });
    await viewport(lead, 1280, 720);
    const opened = Date.now();
    await lead.goto(base);
    await waitUntil(() => server.restarts.length >= 1, '该听的那位连上：服务端应按它的屏幕重新开始一趟', 8000);
    restartedTo(0, 1280, 720);
    const askedAfter = server.restarts[0].at - opened;
    let s = await showing(lead, 1280, 720, '第一次重新开始之后');
    const backAfter = Date.now() - server.restarts[0].at;
    check(s.follows === true && s.placed === 'native', `该听的那一页应是一比一：${JSON.stringify({ follows: s.follows, placed: s.placed })}`);
    check(s.content && s.content.l === 0 && s.content.t === 0 && s.content.w === 1280 && s.content.h === 720,
      `画面应正好摆满窗口：${JSON.stringify(s.content)}`);
    check(s.connects >= 2, `换尺寸是整条重来，页面应重连过：connects=${s.connects}`);
    let cards = await lead.eval('window.__cards');
    check(cards.some((card) => ADJUSTING.includes(card)), `重来的那一会儿页面应说「正在按此屏幕调整画面」，看到的卡片：${JSON.stringify(cards)}`);
    check(!cards.some((card) => STOPPED.includes(card)), `不该说停止：${JSON.stringify(cards)}`);
    // 手机说了「要换尺寸重来」之后，解码器里还排着的旧帧才上屏：不能把它当成「又出画面了」、把「正在调整」冲成
    // 「连接中断」（刚连上就拿到一整段留着的画面的那位最容易撞上；红过）。
    check(!cards.some((card) => LOST.includes(card)), `重来的那一会儿不该说「连接中断」：${JSON.stringify(cards)}`);
    w = await showing(watcher, 1280, 720, '来看的观众跟着接回来');
    check(server.restarts.length === 1, `两位都接回来之后不该再换：${JSON.stringify(server.restarts)}`);

    // 窗口变了（1024×576）：不马上换；稳定 2.5 秒、离上一次够 10 秒才换。
    await viewport(lead, 1024, 576);
    await sleep(2000);
    check(server.restarts.length === 1, '窗口刚变 2 秒：不该已经换了');
    await waitUntil(() => server.restarts.length >= 2, '窗口变了：该按新的屏幕重新开始一趟', 15000);
    restartedTo(1, 1024, 576);
    const apart = server.restarts[1].at - server.restarts[0].at;
    check(apart >= 9800, `两次换尺寸之间应至少隔 10 秒，实际 ${apart} 毫秒`);
    s = await showing(lead, 1024, 576, '第二次重新开始之后');
    check(s.placed === 'native' && s.content.w === 1024 && s.content.h === 576, `第二次之后也应一比一摆满：${JSON.stringify(s.content)}`);
    await showing(watcher, 1024, 576, '来看的观众第二次也接回来');
    check(s.errors.length === 0 && lead.exceptions.length === 0, `页面不应报错：${JSON.stringify(s.errors)} ${JSON.stringify(lead.exceptions)}`);

    // 好好停掉（离上一次换尺寸过了 5 秒）：这是真的收场，说「投屏已停止」。
    await sleep(Math.max(0, 6000 - (Date.now() - server.restarts[1].at)));
    await lead.eval('window.__cards.length = 0');
    await server.stop();
    await lead.waitFor(`${JSON.stringify(STOPPED)}.indexOf(window.__castlink.stats().card) >= 0`, { timeout: 8000, what: '服务端停了：页面应说「投屏已停止」' });
    cards = await lead.eval('window.__cards');
    check(!cards.some((card) => ADJUSTING.includes(card)), `真的收场不该说「正在调整」：${JSON.stringify(cards)}`);
    await lead.close(); lead = null;

    // 换尺寸的那一拆之后手机没回来（另起一个服务，它一说要重新开始就把它杀掉）：页面说「正在调整」，10 秒还没
    // 连回来改说「投屏已停止」。
    gone = await startServer(bin, ['--demo', '--size', '1920x1080', '--follow-screen', '--port', '0', '--bind', '127.0.0.1'], 30);
    alone = await chrome.newPage();
    await alone.send('Page.addScriptToEvaluateOnNewDocument', { source: CARD_LOG });
    await viewport(alone, 1280, 720);
    await alone.goto(`http://127.0.0.1:${gone.port}/`);
    await waitUntil(() => gone.restarts.length >= 1, '另一个服务：该听的那位连上，应要重新开始', 8000);
    gone.child.kill('SIGKILL');
    const killedAt = Date.now();
    await alone.waitFor(`${JSON.stringify(ADJUSTING)}.indexOf(window.__castlink.stats().card) >= 0`, { timeout: 3000, what: '手机没回来：页面先说「正在按此屏幕调整画面」' });
    await sleep(8000);
    let waiting = await stats(alone);
    check(ADJUSTING.includes(waiting.card), `8 秒时应还在说「正在调整」，实际「${waiting.card}」`);
    await alone.waitFor(`${JSON.stringify(STOPPED)}.indexOf(window.__castlink.stats().card) >= 0`, { timeout: 4000, what: '10 秒还没连回来：页面改说「投屏已停止」' });
    const saidStoppedAfter = Date.now() - killedAt;
    check(saidStoppedAfter >= 9500 && saidStoppedAfter <= 12500, `应在 10 秒左右改口，实际 ${saidStoppedAfter} 毫秒`);
    return `来看的观众（follow=0）先到 3.5 秒不换；该听的那位打开页面 ${askedAfter} 毫秒后服务端按 1280x720 重新开始，` +
      `再过 ${backAfter} 毫秒画面回来、一比一摆满，其间页面说「正在按此屏幕调整画面」、没说停止；窗口改成 1024x576 之后隔了 ` +
      `${(apart / 1000).toFixed(1)} 秒才换第二次；两次来看的观众都跟着接回来；最后服务端停掉，页面说「投屏已停止」；` +
      `换尺寸那一拆之后服务端没回来的：页面说「正在调整」，${(saidStoppedAfter / 1000).toFixed(1)} 秒后改说「投屏已停止」`;
  } finally {
    if (lead) await lead.close();
    if (watcher) await watcher.close();
    if (alone) await alone.close();
    await server.stop();
    if (gone) await gone.stop();
  }
}

// H.265 的 codecs 串。WebCodecs 那条路上是页面自己从关键帧里的 SPS 算的（MSE 那条路由手机算，Swift 里有用例）。
// 无 H.265 硬件解码的 Chrome 跑不通整条链路，所以直接叫页面里的那个函数（`__castlink.hvcCodec`）。
// 下面每一行：libx265 编出来的参数集（带起始码，原样）和该得到的串。该得到的串不是照页面的算法推的，是另外两家
// 各自算的：ffmpeg 写 HLS 主清单时的 CODECS、mp4box.js 读 ffmpeg 写的初始化段报的 codec。两家一样的直接用；
// 约束标志占到第二个字节的那三行两家不一样——ffmpeg 的清单只取第二个字节的高四位，mp4box.js 和标准
// （ISO/IEC 14496-15 附录 E：六个字节逐个写，末尾的零字节可省）一致，用的是它。十六进制的大小写照页面的写法
// （大写；浏览器不分）。向量由 ffmpeg libx265 输出 HLS 主清单与 fMP4 初始化段后，分别取 CODECS 与 mp4box.js 解析结果对照生成。
const HVC_VECTORS = [
  ['Main，1920×1080 60 帧', '0000000140010c01ffff01600000030090000003000003007b9594090000000142010101600000030090000003000003007ba003c0801107cb965654a4c2f0168080000003008000001e04000000014401c073c189', 'hvc1.1.6.L123.90'],
  ['Main 10，1920×1080 60 帧', '0000000140010c01ffff02200000030090000003000003007b9594090000000142010102200000030090000003000003007ba003c0801107cad965654a4c2f016808000003000800000301e040000000014401c073c189', 'hvc1.2.4.L123.90'],
  ['Main，320×240', '0000000140010c01ffff01600000030090000003000003003c9594090000000142010101600000030090000003000003003ca00a080f16595952930bc05a020000030002000003003c10000000014401c073c189', 'hvc1.1.6.L60.90'],
  ['Main，3840×2160 60 帧', '0000000140010c01ffff01600000030090000003000003009995940900000001420101016000000300900000030000030099a001e020021c5965654a4c2f016808000003000800000301e040000000014401c073c189', 'hvc1.1.6.L153.90'],
  ['Main，隔行（参数集前面还有别的单元）', '000000014e01010111800000000140010c01ffff01600000030040000003000003007895940900000001420101016000000300400000030000030078a003c0801107cb965654a4c2f0168680000003008000000f04000000014401c073c189000000014e0181010f80', 'hvc1.1.6.L120.40'],
  ['Main，高层', '0000000140010c01ffff21600000030090000003000003007895940900000001420101216000000300900000030000030078a003c0801107cb965654a4c2f0168080000003008000000f04000000014401c073c189', 'hvc1.1.6.H120.90'],
  ['Main 10，高层', '0000000140010c01ffff22200000030090000003000003009995940900000001420101222000000300900000030000030099a003c0801107cad965654a4c2f016808000003000800000300f040000000014401c073c189', 'hvc1.2.4.H153.90'],
  ['扩展档 4:4:4（约束标志占两个字节）', '0000000140010c01ffff0408000003009e0800000300005d959409000000014201010408000003009e0800000300005d9000501005a2cb2b2a5261780b4040000003004000000782000000014401c07318301890', 'hvc1.4.10.L93.9E.8'],  // ffmpeg 的清单写的是 hvc1.4.10.L93.9e（第二个字节只取了高四位）
  ['扩展档 4:2:2 10 位', '0000000140010c01ffff0408000003009d0800000300005d959409000000014201010408000003009d0800000300005db00280802d136595952930bc05a020000003002000000303c1000000014401c073c189', 'hvc1.4.10.L93.9D.8'],  // ffmpeg 的清单写的是 hvc1.4.10.L93.9d（第二个字节只取了高四位）
  ['扩展档 12 位', '0000000140010c01ffff040800000300998800000300005d95940900000001420101040800000300998800000300005da00280802d114a595952930bc05a020000030002000003003c10000000014401c073c189', 'hvc1.4.10.L93.99.88'],  // ffmpeg 的清单写的是 hvc1.4.10.L93.99.8（第二个字节只取了高四位）
];

// 防伪起始码的填充字节（H.265 7.4.2）：两个零字节之后要是跟着 0–3，前面插一个 3；读的时候去掉。
function unescapeRBSP(payload) {
  const out = [];
  let zeros = 0;
  for (const byte of payload) {
    if (zeros >= 2 && byte === 3) { zeros = 0; continue; }
    out.push(byte); zeros = byte === 0 ? zeros + 1 : 0;
  }
  return Buffer.from(out);
}
function escapeRBSP(rbsp) {
  const out = [];
  let zeros = 0;
  for (const byte of rbsp) {
    if (zeros >= 2 && byte <= 3) { out.push(3); zeros = 0; }
    out.push(byte); zeros = byte === 0 ? zeros + 1 : 0;
  }
  return Buffer.from(out);
}

function annexBUnits(hex) {
  const bytes = Buffer.from(hex, 'hex'), units = [];
  let start = -1;
  for (let i = 0; i + 2 < bytes.length; i++) {
    if (bytes[i] !== 0 || bytes[i + 1] !== 0 || bytes[i + 2] !== 1) continue;
    if (start >= 0) units.push(bytes.subarray(start, i > 0 && bytes[i - 1] === 0 ? i - 1 : i));
    start = i + 3; i += 2;
  }
  if (start >= 0) units.push(bytes.subarray(start));
  return units;
}

async function hvcCodecString({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`);
    await page.waitFor('window.__castlink && typeof window.__castlink.hvcCodec === "function"', { timeout: 8000, what: '页面带着 hvcCodec 这个口子' });
    const ask = (bytes) => page.eval(`window.__castlink.hvcCodec(new Uint8Array(${JSON.stringify(Array.from(bytes))}))`);
    const join3 = (units) => Buffer.concat(units.flatMap((unit) => [Buffer.from([0, 0, 1]), unit]));
    const wrong = [];
    const expect = async (what, bytes, want) => {
      const got = await ask(bytes);
      if (got !== want) wrong.push(`${what}：页面给 ${got}，该是 ${want}`);
    };
    for (const [what, head, want] of HVC_VECTORS) {
      await expect(what, Buffer.from(head, 'hex'), want);
      // 起始码写成三个字节的（有的编码器这么出）是同一个串。
      await expect(`${what}（三字节起始码）`, join3(annexBUnits(head)), want);
    }

    // 真编码器出不来的几种：拿第一行的 SPS，改档次信息里的字节（去掉填充字节之后的第 1 到 12 个：档次空间 / 层 /
    // 档次、兼容标志 4 个、约束标志 6 个、级别），再把填充字节加回去。参照同样来自 mp4box.js（改 hvcC 里同一位置的
    // 字节，那里这 12 个字节是原样摆着的）；只有「兼容标志两头都有」那一行 mp4box.js 自己写成了负数，那一行照标准
    //（32 位按位倒过来写十六进制）。
    const units = annexBUnits(HVC_VECTORS[0][1]);
    const kind = (unit) => (unit[0] >> 1) & 0x3f;
    const sps = units.find((unit) => kind(unit) === 33), others = units.filter((unit) => kind(unit) !== 33);
    check(sps && others.length === 2, '第一行里该有 VPS、SPS、PPS 各一个');
    check(escapeRBSP(unescapeRBSP(sps.subarray(2))).equals(sps.subarray(2)), '填充字节去掉再加回去该和原来一样');
    const patched = (patch) => {
      const rbsp = unescapeRBSP(sps.subarray(2));
      for (const [offset, value] of patch) rbsp[offset] = value;
      return join3([others[0], Buffer.concat([sps.subarray(0, 2), escapeRBSP(rbsp)]), others[1]]);
    };
    const synthetic = [
      ['档次空间 1', [[1, 0x41]], 'hvc1.A1.6.L123.90'],
      ['档次空间 2', [[1, 0x81]], 'hvc1.B1.6.L123.90'],
      ['档次空间 3、高层、档次 31、级别 255', [[1, 0xff], [12, 255]], 'hvc1.C31.6.H255.90'],
      ['档次 17', [[1, 0x11]], 'hvc1.17.6.L123.90'],
      ['兼容标志两头都有', [[2, 0xe0], [5, 0x01]], 'hvc1.1.80000007.L123.90'],
      ['约束 90 00 03（一个零后面的 3 不是填充字节；中间的零字节照写）', [[8, 3]], 'hvc1.1.6.L123.90.0.3'],
      ['约束最后一个字节不是零', [[11, 1]], 'hvc1.1.6.L123.90.0.0.0.0.1'],
      ['约束全零（整段省掉）', [[6, 0]], 'hvc1.1.6.L123'],
    ];
    for (const [what, patch, want] of synthetic) await expect(what, patched(patch), want);

    // 别的单元里碰巧有「两个零、随便一个字节、像 SPS 头的字节」：那不是起始码，不能认成 SPS。
    const lookalike = Buffer.from([0x4e, 0x01, 0x05, 0x10, 0x00, 0x00, 0x55, 0x42, 0x01, 0x01, 0x7f, 0xff, 0xff, 0xff, 0xff,
      0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x80]);
    await expect('前面的单元里有像 SPS 头的字节', join3([lookalike, ...units]), HVC_VECTORS[0][2]);

    // 算不出来的时候给保守的默认（Main 档 4.1 级），不抛错、不给半截的串。
    // 这个 SPS 的档次信息占 2 字节头 + 16 字节（里面 3 个防伪起始码的填充字节）：刚好够和差一个字节。
    const fallback = 'hvc1.1.6.L123.B0';
    await expect('只给到级别那个字节为止', join3([sps.subarray(0, 18)]), HVC_VECTORS[0][2]);
    await expect('差一个字节到级别', join3([sps.subarray(0, 17)]), fallback);
    await expect('没有 SPS', join3(others), fallback);
    await expect('空的', Buffer.alloc(0), fallback);

    check(!wrong.length, wrong.join('；'));
    return `${HVC_VECTORS.length} 种 libx265 码流（Main / Main 10 / 高层 / 隔行 / 扩展档两字节约束）× 两种起始码，页面算的串和 ffmpeg、mp4box.js 的一致；` +
      `改字节造的 ${synthetic.length} 种（档次空间、档次 17、兼容标志两头、约束中间的零和末尾、全零）、像 SPS 头的字节、刚好够与差一个字节、没有 SPS 都对`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

async function crossOrigin({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  const attacker = createServer((request, response) => {
    response.writeHead(200, { 'Content-Type': 'text/html' });
    response.end('<!doctype html><title>other site</title>');
  });
  await new Promise((done) => attacker.listen(0, '127.0.0.1', done));
  let page;
  try {
    page = await chrome.newPage();
    await page.goto(`http://127.0.0.1:${attacker.address().port}/`);
    await page.waitFor('document.title === "other site"', { timeout: 5000, what: '第三方页面加载' });
    const attempt = (url) => page.eval(`new Promise(function(done){
      var socket = new WebSocket(${JSON.stringify(url)}), opened = false;
      socket.onopen = function(){ opened = true; socket.close(); done('opened'); };
      socket.onclose = function(){ if (!opened) done('refused'); };
      setTimeout(function(){ done('timeout'); }, 4000);
    })`);
    const foreign = await attempt(`ws://127.0.0.1:${server.port}/stream`);
    check(foreign === 'refused', `跨源网页连 WebSocket 应被拒，实际 ${foreign}`);
    // 对照：接收页自己（同源）能连上。
    await page.goto(`http://127.0.0.1:${server.port}/`);
    await page.waitFor('window.__castlink && window.__castlink.stats().ws === 1', { timeout: 8000, what: '同源页面连上' });
    return '第三方页面的 WebSocket 被拒（403），接收页自身正常连上';
  } finally {
    if (page) await page.close();
    attacker.closeAllConnections();
    await new Promise((done) => attacker.close(done));
    await server.stop();
  }
}

function lanAddress() {
  for (const list of Object.values(networkInterfaces())) {
    for (const entry of list || []) { if (entry.family === 'IPv4' && !entry.internal) return entry.address; }
  }
  return null;
}

/**
 * 新来的观众从接收端手里留着的那一段接上（最近一个关键帧和它之后的每一帧，关键帧到了之后 2 秒以内），不向内容源
 * 要关键帧——内容源是车载界面时，每要一次手机就把编码器拆了重建，所有观众的画面都跟着糊一下。
 * 码流 300 帧一圈（10 秒）、一圈只有开头一个关键帧（真手机平时就是这样：不要就不出）：
 * - 关键帧刚过去的时候打开的页面：很快出画面；这期间服务端没有收到要关键帧、也没有再发过关键帧——它只能是从
 *   留着的那一段起的；出来的画面和先在看的那一位是同一幅（追到了最新，不是停在几秒前）；
 * - 关键帧过去 3 秒以上才打开的页面：照旧要一个（服务端跳到下一个关键帧），然后出画面。
 */
async function lateJoinKeptFrames({ bin, chrome }, { name, query, expectDecoder }) {
  const clip = join(work, 'long-group-300.h264');
  makeLongGroupClip(clip, 300);
  const server = await startServer(bin, ['--h264', clip, '--loop', '--keyframe-on-request', '--port', '0', '--bind', '127.0.0.1']);
  const url = `http://127.0.0.1:${server.port}/${query}`;
  const showing = 'window.__castlink && window.__probe.seen.length > 5';
  const shown = (page) => page.eval('window.__probe.read()');
  const pages = [];
  try {
    pages.push(await openPage(chrome, url));
    await pages[0].waitFor(showing, { timeout: 12000, what: '先来的那一位出画面' });
    const first = await stats(pages[0]);
    check(first.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${first.decoder}`);

    // 等码流自己轮到一个关键帧，它刚过去就打开第二位。
    const keysSeen = server.keys.length;
    await waitUntil(() => server.keys.length > keysSeen, '码流轮到下一个关键帧', 14000);
    const requests = server.keyframeRequests, keys = server.keys.length, opened = Date.now();
    pages.push(await openPage(chrome, url));
    await pages[1].waitFor(showing, { timeout: 4000, what: '关键帧刚过去时打开的那一位出画面' });
    const tookMs = Date.now() - opened;
    check(server.keys.length === keys, `它出画面之前服务端不该再发关键帧（它得是从留着的那一段起的）：${server.keys.length - keys} 个`);
    check(server.keyframeRequests === requests, `它不该向服务端要关键帧：多了 ${server.keyframeRequests - requests} 次`);
    // 追到了最新：和先在看的那一位是同一幅（差不出三帧；帧号按 256 绕回）。
    let worst = 0;
    for (let sample = 0; sample < 10; sample++) {
      const [a, b] = await Promise.all([shown(pages[0]), shown(pages[1])]);
      check(a >= 0 && b >= 0, `两位都该有画面：${a} / ${b}`);
      worst = Math.max(worst, Math.min((a - b + 256) % 256, (b - a + 256) % 256));
      await sleep(50);
    }
    check(worst <= 3, `后来的那一位应追到最新：和先来的那一位差到 ${worst} 帧`);
    const second = await stats(pages[1]);
    check(second.decoder === expectDecoder && second.errors.length === 0, `后来的那一位：${second.decoder}，报错 ${JSON.stringify(second.errors)}`);
    check(server.keyframeRequests === requests, `到这时服务端还是没有多收到要关键帧：多了 ${server.keyframeRequests - requests} 次`);
    await pages[1].screenshot(join(out, `${name}.png`));

    // 关键帧过去 3 秒以上（离下一圈开头还有两秒多）才打开的：照旧要一个。
    await waitUntil(() => { const age = Date.now() - server.keys[server.keys.length - 1].at; return age > 3200 && age < 6500; }, '离上一个关键帧 3 秒以上', 14000);
    const lateRequests = server.keyframeRequests, lateKeys = server.keys.length;
    pages.push(await openPage(chrome, url));
    await waitUntil(() => server.keyframeRequests > lateRequests, '过了时限才来的那一位要了关键帧', 4000);
    await pages[2].waitFor(showing, { timeout: 4000, what: '过了时限才来的那一位出画面' });
    check(server.keys.length > lateKeys, '它是从要来的那个关键帧起的');
    const third = await stats(pages[2]);
    check(third.errors.length === 0, `过了时限才来的那一位不应报错：${JSON.stringify(third.errors)}`);
    for (const page of pages.slice(0, 2)) {
      const still = await stats(page);
      check(still.errors.length === 0, `多出一个关键帧，先在看的不应报错：${JSON.stringify(still.errors)}`);
    }
    return `关键帧刚过去时打开：${tookMs}ms 出画面，没向服务端要关键帧，和先来的那一位最多差 ${worst} 帧；过了 3 秒才打开：要了 1 个`;
  } finally {
    for (const page of pages) await page.close();
    await server.stop();
  }
}

/**
 * 同一个页面连着刷新（车机上手一抖多点了几下、页面自己反复重连）：内容源是车载界面时，每要一个关键帧手机就把
 * 编码器拆了重建、所有观众的画面都跟着糊一下。所以同一个页面 5 秒里最多为「刚连上」要一次关键帧；紧挨着上一个
 * 关键帧（2 秒以内）刷新的那几次从接收端留着的那一段接上，不用要；别的几次等到离上一次要够 5 秒再要。
 * 码流 900 帧一圈（30 秒）、只有开头一个关键帧、应请求出关键帧。先看着，等离上一个关键帧 3 秒以上、离上一次要
 * 6 秒以上，然后刷新 5 次，前后 10 秒左右：
 *   第 1 次：马上要得到；第 2 次（刚出画面就刷）：留着的那一段还新鲜，不用要；第 3 次（关键帧过去 2.3 秒以上再刷）：
 *   留着的过了时限、离上一次要还不到 5 秒——等着，够 5 秒了要到；第 4 次（刚出画面就刷）：不用要；第 5 次
 *   （关键帧又过去 2.3 秒以上）：又等。
 * 看的是：服务端这期间正好收到 3 次要关键帧，一次和一次之间不短于 5 秒；每次刷新之后都重新出画面，各用了多久
 * （等着的那两次也不超过 5 秒多一点）；页面不报错。
 */
async function reloadStorm({ bin, chrome }, { name, query, expectDecoder }) {
  const clip = join(work, 'long-group-900.h264');
  makeLongGroupClip(clip, 900);
  const server = await startServer(bin, ['--h264', clip, '--loop', '--keyframe-on-request', '--port', '0', '--bind', '127.0.0.1']);
  const asked = [];
  server.child.stdout.on('data', (chunk) => {
    for (const line of String(chunk).split('\n')) { if (line.includes('"keyframeRequest"')) asked.push(Date.now()); }
  });
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`);
    const showing = 'window.__castlink && !window.__leaving && window.__probe.seen.length > 5';
    await page.waitFor(showing, { timeout: 12000, what: '首次出画面' });
    const first = await stats(page);
    check(first.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${first.decoder}`);
    const viewer = await page.eval("localStorage.getItem('clViewer')");
    check(viewer, '页面应把自己的编号存进本地存储（刷新之后还是它）');
    await waitUntil(() => {
      const keyAge = Date.now() - server.keys[server.keys.length - 1].at;
      const askAge = asked.length ? Date.now() - asked[asked.length - 1] : Infinity;
      return keyAge > 3200 && keyAge < 15000 && askAge > 6000;
    }, '离上一个关键帧 3 秒以上、离上一次要 6 秒以上', 40000);
    const before = asked.length, keysBefore = server.keys.length;
    const took = [];
    const reload = async () => {
      const at = Date.now();
      await page.eval('window.__leaving = true');
      await page.send('Page.reload');
      await page.waitFor(showing, { timeout: 8000, interval: 20, what: `第 ${took.length + 1} 次刷新之后重新出画面` });
      took.push(Date.now() - at);
      return at;
    };
    const keyAge = () => Date.now() - server.keys[server.keys.length - 1].at;
    const started = await reload();
    await sleep(300);
    await reload();
    await waitUntil(() => keyAge() > 2300, '留着的那一段过了时限（第 3 次刷新之前）', 5000);
    await reload();
    await reload();
    await waitUntil(() => keyAge() > 2300, '留着的那一段过了时限（第 5 次刷新之前）', 5000);
    await reload();
    const span = Date.now() - started;
    await sleep(600);
    const gaps = asked.slice(before + 1).map((at, index) => at - asked[before + index]);
    const report = `${expectDecoder}：刷新 5 次（前后 ${(span / 1000).toFixed(1)} 秒），各 ${took.join(' / ')} 毫秒重新出画面；`
      + `服务端收到 ${asked.length - before} 次要关键帧，相隔 ${gaps.join(' / ')} 毫秒`;
    check(await page.eval("localStorage.getItem('clViewer')") === viewer, '刷新之后页面的编号应不变');
    check(asked.length - before === 3, `应正好要 3 次：${report}`);
    check(gaps.every((gap) => gap >= 4700), `一次和一次之间不应短于 5 秒：${report}`);
    check(server.keys.length - keysBefore === 3, `服务端应正好多发 3 个关键帧：${server.keys.length - keysBefore} 个`);
    check(took[0] <= 2500 && took[1] <= 2500 && took[3] <= 2500, `要得到 / 接得上留着的那一段的那三次应很快出画面：${report}`);
    check(took[2] >= 1000 && took[4] >= 1000, `等着的那两次不该马上出画面（出了就是没等、多要了）：${report}`);
    check(took.every((ms) => ms <= 6500), `哪一次都不该等过 5 秒多一点：${report}`);
    const last = await stats(page);
    check(last.errors.length === 0, `不应报错：${JSON.stringify(last.errors)}`);
    await page.screenshot(join(out, `${name}.png`));
    return report;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 解码接连出错的页面（这块屏解不了这路画面、解码器一直起不来）不能一秒重连两三回：它每重连一回，手机那头都要
 * 重新给它一遍画面、多半还要向手机要一个关键帧，别的观众跟着一直糊。页面自己一次比一次等得久——0.3、1、3 秒，
 * 之后每 8 秒一次；好好放了 5 秒以上才出的错还是马上重连。「出错」是自动化替它喊的（window.__castlink.recover()，
 * 和页面里解码出错时走的是同一个函数）。
 */
async function decodeErrorBackoff({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`);
    const showing = 'window.__castlink && window.__castlink.stats().haveVideo && window.__castlink.stats().ws === 1';
    await page.waitFor(showing, { timeout: 12000, what: '首次出画面' });
    // 出一次「错」：量从喊出错到重新连上用了多久。
    const strike = async () => {
      const before = (await stats(page)).connects, at = Date.now();
      await page.eval('window.__castlink.recover()');
      await page.waitFor(`window.__castlink.stats().connects > ${before}`, { timeout: 15000, what: '出错之后重新连上' });
      return Date.now() - at;
    };
    // 一连上就出错，连着四回：0.3、1、3、8 秒（各 ±20% 的抖动，加上连接本身的工夫）。
    const waits = [];
    for (let i = 0; i < 4; i++) waits.push(await strike());
    const ranges = [[200, 800], [750, 1600], [2300, 4000], [6300, 10500]];
    waits.forEach((ms, i) => check(ms >= ranges[i][0] && ms <= ranges[i][1],
      `接连出错的第 ${i + 1} 回应等 ${ranges[i][0]}–${ranges[i][1]} 毫秒才重连：实际 ${waits.join(' / ')} 毫秒`));
    const struck = await stats(page);
    check(struck.recovers === 4 && struck.strikes === 4, `页面应记着接连出了四回错：${JSON.stringify({ recovers: struck.recovers, strikes: struck.strikes })}`);
    // 这回让它好好放 5 秒以上再出错：马上重连，账也清了。
    await page.waitFor(showing, { timeout: 12000, what: '第四回之后重新出画面' });
    await sleep(5600);
    const calm = await strike();
    check(calm >= 200 && calm <= 800, `好好放了 5 秒以上才出的错应马上重连：${calm} 毫秒`);
    const after = await stats(page);
    check(after.strikes === 0, `好好放过一阵之后，接连出错的账应清掉：${after.strikes}`);
    await page.waitFor(showing, { timeout: 12000, what: '最后重新出画面' });
    return `接连出错四回，重连前各等 ${waits.join(' / ')} 毫秒；好好放了 5.6 秒之后再出错，${calm} 毫秒就重连`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 页面向手机自报的数从这条连接算起。页面一直开着、重连了一回又一回：以前报的是
 * 从打开页面算起的累计数，手机那头的记录里就成了「这一趟一幅画面都没给它，它却说收到了几千帧」。三条连接：
 * - 甲：好好放 5 秒以上（收到 150 帧以上），自报里没有错；
 * - 乙：甲上出了一次「错」（自动化替它喊的，和页面里解码出错走的是同两个函数）之后重连的。头一份自报里收到的
 *   帧数不超过页面在乙上实际收到的（带着甲的就超了）、显示的不比收到的多、错 1 次——甲上出的那一次，当时连接
 *   当场就不要了，来不及报；之后的自报里显示的帧数是正的（老浏览器读的那个数每次重连从头数，没垫上就一直是 0）；
 * - 丙：乙上没出错、只是又重连了一回。自报里错 0 次——报过的不再带着。
 * `oldCounter`：把 requestVideoFrameCallback 拿掉，逼页面走老浏览器读帧数的那条路。
 */
async function reportPerConnection({ bin, clip, chrome }, { name, query, expectDecoder, oldCounter = false }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/${query}`,
      oldCounter ? 'delete HTMLVideoElement.prototype.requestVideoFrameCallback;' : '');
    await page.waitFor('window.__castlink && window.__castlink.stats().framesIn > 150 && window.__castlink.stats().framesShown > 150',
      { timeout: 15000, what: '甲上收到、显示 150 帧以上' });
    await waitUntil(() => server.reports.some((r) => r.framesShown > 0), '甲上的自报里显示的帧数是正的', 6000);
    const onA = server.reports[server.reports.length - 1];
    check(onA.decoder === expectDecoder, `应走 ${expectDecoder}，实际 ${onA.decoder}`);
    check(onA.errors === 0 && onA.lastError === '', `甲上没出过错：${JSON.stringify(onA)}`);
    // 重连一回，取新连接上的一份自报（旧连接一关就不再报，等到新的连上时旧的那几份早到了），连同那一刻页面
    // 自己的累计数。
    const next = async (script, what) => {
      const before = await stats(page);
      await page.eval(script);
      await page.waitFor(`window.__castlink.stats().connects > ${before.connects} && window.__castlink.stats().ws === 1`,
        { timeout: 15000, what: `${what}：重新连上` });
      const mark = server.reports.length;
      await waitUntil(() => server.reports.length > mark, `${what}：新连接上的一份自报`, 6000);
      return { before, mark, first: server.reports[mark], now: await stats(page) };
    };
    const b = await next("window.__castlink.fail('自动化喊的错'); window.__castlink.recover()", '乙');
    const onB = b.now.framesIn - b.before.framesIn;
    check(b.first.framesIn <= onB,
      `乙上的自报里「收到」应从这条连接算起：报了 ${b.first.framesIn}，页面在乙上一共才收到 ${onB}（甲上收到过 ${b.before.framesIn}）`);
    check(b.first.framesShown <= b.first.framesIn, `显示的不该比收到的多：${JSON.stringify(b.first)}`);
    check(b.first.errors === 1 && b.first.lastError === '自动化喊的错',
      `甲上出的那一次错要到乙上才报得出去：${JSON.stringify({ errors: b.first.errors, lastError: b.first.lastError })}`);
    // 乙上收到 30 帧以上之后的那一份自报里，显示的帧数得是正的。老浏览器读的那个数重连后从头数：没垫上之前那
    // 一段的话，要等它数过甲上的 150 多帧（5 秒以上）才转正，这里早就该有了。
    const settled = () => server.reports.slice(b.mark).find((r) => r.framesIn >= 30);
    await waitUntil(() => settled(), '乙上收到 30 帧以上之后的一份自报', 8000);
    check(settled().framesShown > 0 && settled().framesIn < 150,
      `乙上收到了 ${settled().framesIn} 帧，自报里显示的帧数该是正的：${JSON.stringify(server.reports.slice(b.mark).map((r) => [r.framesIn, r.framesShown]))}`);
    const c = await next('window.__castlink.recover()', '丙');
    check(c.first.errors === 0 && c.first.lastError === '', `乙上报过的错丙上不再带着：${JSON.stringify({ errors: c.first.errors, lastError: c.first.lastError })}`);
    check(c.first.framesIn <= c.now.framesIn - c.before.framesIn, `丙的头一份自报里「收到」应从这条连接算起：${c.first.framesIn}`);
    const s = await stats(page);
    check(s.errors.length === 1, `页面自己的累计数不跟着清：${JSON.stringify(s.errors)}`);
    return `${expectDecoder}${oldCounter ? '（老浏览器读帧数的那条路）' : ''}：甲上收到 ${b.before.framesIn} 帧；乙的头一份自报 收到 ${b.first.framesIn} / 显示 ${b.first.framesShown} / 错 ${b.first.errors}；`
      + `丙的头一份自报 收到 ${c.first.framesIn} / 错 ${c.first.errors}`;
  } finally {
    if (page) await page.close();
    await server.stop();
  }
}

/**
 * 没了动静的观众，服务端自己发现并关掉（BrowserViewerSilence：每 10 秒向观众发一个 WebSocket ping，20 秒没从它
 * 那儿收到任何东西就关）。设备关了机、走出了网络的观众不会发 FIN，画面静着的时候谁也发现不了它没了，手机上
 * 「几位在看」跟着多算。这里走的是真 TCP、真的钟：
 * - 一条自己握手的原始连接，握完手一个字节都不再发、ping 也不回：一连上收到一条 hello，10 秒左右收到一个
 *   ping，20 秒左右被关掉，没有关闭帧（对端多半已经不在，发了也是堵着）；
 * - 真 Chrome 里页面脚本另开的一条 WebSocket，脚本一句话不说——回 pong 的只有浏览器自己的网络栈：35 秒之后
 *   还开着（浏览器要是不替页面回 pong，它 20 秒就没了）；
 * - 接收页自己那一条当然也还在、画面还在走。
 */
async function silentViewer({ bin, clip, chrome }) {
  const server = await startServer(bin, ['--h264', clip, '--loop', '--port', '0', '--bind', '127.0.0.1']);
  let page, raw;
  try {
    page = await openPage(chrome, `http://127.0.0.1:${server.port}/`);
    const showing = 'window.__castlink && window.__castlink.stats().haveVideo && window.__castlink.stats().ws === 1';
    await page.waitFor(showing, { timeout: 12000, what: '接收页出画面' });
    // 页面里另开一条：不说「准备好了」，之后一句话也不说。
    await page.eval(`(function(){
      var socket = new WebSocket('ws://127.0.0.1:${server.port}/stream');
      window.__quiet = { socket: socket, closed: false, openedAt: 0 };
      socket.onopen = function(){ window.__quiet.openedAt = Date.now(); };
      socket.onclose = function(){ window.__quiet.closed = true; };
    })()`);
    await page.waitFor('window.__quiet.openedAt > 0', { timeout: 5000, what: '页面里另开的那一条连上' });

    // 原始连接：握手，然后只收不发。
    const seen = { pings: [], texts: 0, closeFrames: 0, others: 0, closedAt: 0, connectedAt: 0 };
    raw = connectTCP({ host: '127.0.0.1', port: server.port });
    await new Promise((done, fail) => { raw.once('connect', done); raw.once('error', fail); });
    raw.write(`GET /stream HTTP/1.1\r\nHost: 127.0.0.1:${server.port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n`
      + 'Sec-WebSocket-Key: AQIDBAUGBwgJCgsMDQ4PEA==\r\nSec-WebSocket-Version: 13\r\n\r\n');
    let buffer = Buffer.alloc(0), upgraded = false;
    raw.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      if (!upgraded) {
        const end = buffer.indexOf('\r\n\r\n');
        if (end < 0) return;
        check(buffer.subarray(0, end).toString().startsWith('HTTP/1.1 101'), `原始连接应升级成功：${buffer.subarray(0, end)}`);
        upgraded = true;
        seen.connectedAt = Date.now();
        buffer = buffer.subarray(end + 4);
      }
      // 服务端的帧不掩码：第一个字节低四位是类型，第二个字节是长度（这里只会有很短的控制帧）。
      while (buffer.length >= 2) {
        const length = buffer[1] & 0x7f;
        if (length >= 126 || buffer.length < 2 + length) break;
        const opcode = buffer[0] & 0x0f;
        if (opcode === 0x9) seen.pings.push(Date.now() - seen.connectedAt);
        else if (opcode === 0x8) seen.closeFrames++;
        else if (opcode === 0x1) seen.texts++;
        else seen.others++;
        buffer = buffer.subarray(2 + length);
      }
    });
    raw.on('error', () => {});
    raw.on('close', () => { seen.closedAt = Date.now(); });
    const deadline = Date.now() + 34000;
    while (!seen.closedAt && Date.now() < deadline) await sleep(100);
    check(seen.connectedAt > 0, '原始连接没有升级成功');
    check(seen.closedAt > 0, `握完手就没了动静的连接 34 秒了还没被关：${JSON.stringify(seen)}`);
    const closedAfter = seen.closedAt - seen.connectedAt;
    check(seen.pings.length === 1 && seen.pings[0] >= 8500 && seen.pings[0] <= 12500,
      `被关之前应在 10 秒左右收到一个 ping：${JSON.stringify(seen.pings)}`);
    check(closedAfter >= 18500 && closedAfter <= 23500, `应在 20 秒左右被关：${closedAfter} 毫秒`);
    check(seen.closeFrames === 0 && seen.others === 0 && seen.texts === 1,
      `除了一连上的那条 hello 和一个 ping 不该有别的，关的时候不发关闭帧：${JSON.stringify(seen)}`);

    // 页面里另开的那一条：开了 35 秒之后还在。
    const opened = await page.eval('window.__quiet.openedAt');
    const wait = opened + 35000 - Date.now();
    if (wait > 0) await sleep(wait);
    const quiet = await page.eval('({ state: window.__quiet.socket.readyState, closed: window.__quiet.closed, age: Date.now() - window.__quiet.openedAt })');
    check(quiet.state === 1 && !quiet.closed, `页面一句话不说的那一条 35 秒后应还开着（浏览器自己回 pong）：${JSON.stringify(quiet)}`);
    const receiver = await stats(page);
    check(receiver.ws === 1 && receiver.connects === 1, `接收页自己那一条应一直连着、没重连过：${JSON.stringify({ ws: receiver.ws, connects: receiver.connects })}`);
    return `不回 ping 的原始连接：${seen.pings[0]} 毫秒时收到 ping，${closedAfter} 毫秒时被关、没有关闭帧；`
      + `Chrome 里页面不说话的那一条 ${quiet.age} 毫秒后还开着；接收页没重连过`;
  } finally {
    if (raw) raw.destroy();
    if (page) await page.close();
    await server.stop();
  }
}

// ---------- 主流程 ----------

const cases = [
  ['fmp4-offline', (ctx) => offlineMux(ctx)],
  ['webcodecs-play-once', (ctx) => playOnce(ctx, { name: 'webcodecs-play-once', query: '', expectDecoder: 'webcodecs', secure: true })],
  ['mse-play-once', (ctx) => playOnce(ctx, { name: 'mse-play-once', query: '?decoder=mse', expectDecoder: 'mse' })],
  // 老车机的浏览器没有 PointerEvent：页面走的是 touchstart / mousedown 那条老路。真 Chrome 里把它拿掉，整套触控再跑一遍。
  ['mse-play-once-without-pointer-events', (ctx) => playOnce(ctx, {
    name: 'mse-play-once-without-pointer-events', query: '?decoder=mse', expectDecoder: 'mse',
    extraScript: 'try { delete window.PointerEvent; } catch (e) {} window.PointerEvent = undefined;',
    precondition: async (page) => check((await page.eval('typeof window.PointerEvent')) === 'undefined', '前提：页面里没有 PointerEvent'),
  })],
  ['mse-auto-on-insecure-origin', (ctx) => {
    const address = lanAddress();
    if (!address) return { skipped: '这台机器没有非回环 IPv4，无法构造非安全上下文' };
    // 用局域网 IP 打开 = 非安全上下文：浏览器不暴露 WebCodecs，页面必须自己退到 MSE。
    return playOnce(ctx, { name: 'mse-auto-insecure', query: '', expectDecoder: 'mse', host: address, bind: '0.0.0.0', secure: false });
  }],
  ['webcodecs-long-run', (ctx) => longRun(ctx, { name: 'webcodecs-long-run', query: '', expectDecoder: 'webcodecs', seconds: 8 })],
  ['mse-long-run', (ctx) => longRun(ctx, { name: 'mse-long-run', query: '?decoder=mse', expectDecoder: 'mse', seconds: 46 })],
  ['mse-background-resume', (ctx) => backgroundResume(ctx, { name: 'mse-background-resume', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['mse-keyframe-on-demand', (ctx) => mseKeyframeOnDemand(ctx)],
  ['webcodecs-background-resume', (ctx) => backgroundResume(ctx, { name: 'webcodecs-background-resume', query: '', expectDecoder: 'webcodecs' })],
  ['mse-freeze-recovers', (ctx) => freezeRecovers(ctx, { query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-freeze-recovers', (ctx) => freezeRecovers(ctx, { query: '', expectDecoder: 'webcodecs' })],
  ['mse-60fps-burst', (ctx) => burst(ctx, { name: 'mse-60fps-burst', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-60fps-burst', (ctx) => burst(ctx, { name: 'webcodecs-60fps-burst', query: '', expectDecoder: 'webcodecs' })],
  ['demo-1080p60-webcodecs', (ctx) => demoStream(ctx, { name: 'demo-1080p60-webcodecs', query: '', expectDecoder: 'webcodecs', size: '1920x1080', fps: 60, seconds: demoSeconds ?? 10 })],
  ['demo-1080p60-mse', (ctx) => demoStream(ctx, { name: 'demo-1080p60-mse', query: '?decoder=mse', expectDecoder: 'mse', size: '1920x1080', fps: 60, seconds: demoSeconds ?? 10 })],
  ['demo-720p30-mse', (ctx) => demoStream(ctx, { name: 'demo-720p30-mse', query: '?decoder=mse', expectDecoder: 'mse', size: '1280x720', fps: 30, seconds: demoSeconds ?? 8, steadyLossKnown: true })],
  ['mse-reconnect', (ctx) => reconnect(ctx, { name: 'mse-reconnect', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-reconnect', (ctx) => reconnect(ctx, { name: 'webcodecs-reconnect', query: '', expectDecoder: 'webcodecs' })],
  ['mse-stale-connection', (ctx) => staleConnection(ctx, { name: 'mse-stale-connection', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-stale-connection', (ctx) => staleConnection(ctx, { name: 'webcodecs-stale-connection', query: '', expectDecoder: 'webcodecs' })],
  ['quick-reconnect', (ctx) => quickReconnect(ctx, { name: 'quick-reconnect', query: '', expectDecoder: 'webcodecs' })],
  ['webcodecs-report-per-connection', (ctx) => reportPerConnection(ctx, { name: 'webcodecs-report-per-connection', query: '', expectDecoder: 'webcodecs' })],
  ['mse-report-per-connection', (ctx) => reportPerConnection(ctx, { name: 'mse-report-per-connection', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['mse-old-counter-report-per-connection', (ctx) => reportPerConnection(ctx, { name: 'mse-old-counter-report-per-connection', query: '?decoder=mse', expectDecoder: 'mse', oldCounter: true })],
  ['webcodecs-window-resize', (ctx) => windowResize(ctx, { name: 'webcodecs-window-resize', query: '', expectDecoder: 'webcodecs' })],
  ['mse-window-resize', (ctx) => windowResize(ctx, { name: 'mse-window-resize', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-native-size', (ctx) => nativeSize(ctx, { name: 'webcodecs-native-size', query: '', expectDecoder: 'webcodecs' })],
  ['mse-native-size', (ctx) => nativeSize(ctx, { name: 'mse-native-size', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-fit-window', (ctx) => fitWindow(ctx, { name: 'webcodecs-fit-window', query: '', expectDecoder: 'webcodecs' })],
  ['mse-fit-window', (ctx) => fitWindow(ctx, { name: 'mse-fit-window', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-size-change', (ctx) => sizeChange(ctx, { name: 'webcodecs-size-change', query: '', expectDecoder: 'webcodecs' })],
  ['mse-size-change', (ctx) => sizeChange(ctx, { name: 'mse-size-change', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-color-matrix', (ctx) => colorMatrix(ctx, { query: '', expectDecoder: 'webcodecs' })],
  ['mse-color-matrix', (ctx) => colorMatrix(ctx, { query: '?decoder=mse', expectDecoder: 'mse' })],
  ['webcodecs-color-streams', (ctx) => colorStreams(ctx, { query: '', expectDecoder: 'webcodecs' })],
  ['mse-color-streams', (ctx) => colorStreams(ctx, { query: '?decoder=mse', expectDecoder: 'mse' })],
  ['page-reloads-after-app-update', (ctx) => pageReloadsAfterAppUpdate(ctx)],
  ['audio', (ctx) => audio(ctx)],
  ['audio-two-lanes', (ctx) => audioTwoLanes(ctx)],
  ['audio-batched', (ctx) => audioBatched(ctx)],
  ['audio-reconnect', (ctx) => audioReconnect(ctx)],
  ['audio-media-lane', (ctx) => audioMediaLane(ctx)],
  ['audio-quick-reconnect', (ctx) => audioQuickReconnect(ctx)],
  ['two-viewers', (ctx) => twoViewers(ctx)],
  ['decode-error-backoff', (ctx) => decodeErrorBackoff(ctx)],
  ['webcodecs-reload-storm', (ctx) => reloadStorm(ctx, { name: 'webcodecs-reload-storm', query: '', expectDecoder: 'webcodecs' })],
  ['mse-reload-storm', (ctx) => reloadStorm(ctx, { name: 'mse-reload-storm', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['silent-viewer', (ctx) => silentViewer(ctx)],
  ['webcodecs-late-join-kept-frames', (ctx) => lateJoinKeptFrames(ctx, { name: 'webcodecs-late-join-kept-frames', query: '', expectDecoder: 'webcodecs' })],
  ['mse-late-join-kept-frames', (ctx) => lateJoinKeptFrames(ctx, { name: 'mse-late-join-kept-frames', query: '?decoder=mse', expectDecoder: 'mse' })],
  ['end-of-cast', (ctx) => endOfCast(ctx)],
  ['hvc-codec-string', (ctx) => hvcCodecString(ctx)],
  ['follow-screen', (ctx) => followScreen(ctx)],
  ['cross-origin-websocket', (ctx) => crossOrigin(ctx)],
];

const selected = cases.filter(([name]) => !only || name.includes(only));
if (!selected.length) { console.error(`没有名字含「${only}」的用例`); process.exit(2); }

const bin = previewBinary();
const clip = join(work, 'clip.h264');
makeClip(clip);
const clip60 = join(work, 'clip60.h264');
makeClip(clip60, 60, 180);
const chrome = await launchChrome();
console.log(`· 浏览器：${chrome.version.Browser}；被测：${bin}`);
console.log(`· 产物目录：${out}\n`);

const results = [];
try {
  for (const [name, run] of selected) {
    const started = Date.now();
    try {
      const detail = await run({ bin, clip, clip60, chrome });
      if (detail && detail.skipped) {
        results.push([name, 'SKIP']);
        console.log(`SKIP  ${name}：${detail.skipped}`);
      } else {
        results.push([name, 'PASS']);
        console.log(`PASS  ${name}（${((Date.now() - started) / 1000).toFixed(1)}s）\n      ${detail}`);
      }
    } catch (error) {
      if (error instanceof TooCrowded) {
        results.push([name, 'BUSY']);
        console.log(`BUSY  ${name}（${((Date.now() - started) / 1000).toFixed(1)}s）\n      ${error.message}`);
        continue;
      }
      results.push([name, 'FAIL']);
      console.log(`FAIL  ${name}（${((Date.now() - started) / 1000).toFixed(1)}s）\n      ${error instanceof CheckFailed ? error.message : error.stack}`);
    }
  }
} finally {
  await chrome.close();
  if (out !== work) rmSync(work, { recursive: true, force: true });
}

const count = (status) => results.filter(([, value]) => value === status).length;
const busy = results.filter(([, value]) => value === 'BUSY').map(([name]) => name);
console.log(`\n合计：${count('PASS')} 通过，${count('FAIL')} 失败，${count('SKIP')} 跳过` +
  (busy.length ? `，${busy.length} 没法判（机器太挤，要在闲的时候补跑：${busy.join('、')}）` : ''));
// 有失败是 1；没有失败、可是有没法判的是 3——不算过，也不算页面的毛病。
process.exit(count('FAIL') ? 1 : busy.length ? 3 : 0);
