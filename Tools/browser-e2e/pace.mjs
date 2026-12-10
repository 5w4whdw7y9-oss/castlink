#!/usr/bin/env node
// 把一段录下来的 H.264 码流照**录的时候每一帧到的时刻**写到标准输出，接给 `castlink-preview serve --h264 -`：
// 浏览器那头看到的就是当时那样一阵一阵来的帧（真手机的码流不是匀速的：画面动起来每秒 60 帧，静着的时候
// 一秒几帧），不是按固定帧率重新排过的。
//
// 用法：
//   node Tools/browser-e2e/pace.mjs <码流.h264> <逐帧时刻.jsonl> [--loops N] [--speed 倍数] \
//     | castlink-preview serve --h264 - --port 0 --bind 127.0.0.1
//   两个文件用 stream-facts.mjs 从录像里摊出来：
//     node Tools/browser-e2e/stream-facts.mjs <录像> --h264 码流.h264 --frames 逐帧时刻.jsonl
//   --loops N    从头再放 N 遍（默认 1）。每一遍都从开头那个关键帧起，中间隔一个平常的帧间隔。
//   --speed 倍数 时刻除以这个数（2 = 快一倍）。默认 1。
//
// 逐帧时刻那个文件一行一帧（JSON），用到的只有 `arrivedMs`：这一帧到的时刻，从头一帧算起的毫秒数。行数要和
// 码流里的帧数一样。
//
// 每一帧后面跟一个「访问单元分隔符」和半个起始码：读管道的那一头要看到下一个单元开头才肯把这一帧交出去，
// 不垫这一小段的话每一帧都要等下一帧来了才发，时刻就都晚了一帧。
import { readFileSync } from 'node:fs';

/** Annex-B 码流切成一个个 NAL（不带起始码）。 */
export function splitNALs(bytes) {
  const nals = [];
  let start = -1;
  for (let i = 0; i + 3 <= bytes.length; i++) {
    if (bytes[i] === 0 && bytes[i + 1] === 0 && bytes[i + 2] === 1) {
      if (start >= 0) {
        let end = i;
        while (end > start && bytes[end - 1] === 0) end--;
        if (end > start) nals.push(bytes.subarray(start, end));
      }
      start = i + 3;
      i += 2;
    }
  }
  if (start >= 0 && start < bytes.length) nals.push(bytes.subarray(start));
  return nals;
}

/** NAL 归成一帧一帧：参数集、补充信息跟着后面那一帧；一帧有几片的，后面几片归在同一帧里。 */
export function groupFrames(nals) {
  const frames = [];
  let current = [], hasPicture = false;
  for (const nal of nals) {
    const type = nal[0] & 0x1f;
    const picture = type >= 1 && type <= 5;
    // 片头第一个数是「这一片从第几个宏块起」，0 写成单独一个 1：这一片是一帧的头一片。
    const opens = picture ? nal.length >= 2 && (nal[1] & 0x80) !== 0 : [6, 7, 8, 9].includes(type);
    if (hasPicture && opens) {
      frames.push(current);
      current = [];
      hasPicture = false;
    }
    current.push(nal);
    if (picture) hasPicture = true;
  }
  if (hasPicture) frames.push(current);
  return frames;
}

const START = Buffer.from([0, 0, 0, 1]);
/** 一帧写出去的字节：各个 NAL 带起始码，后面垫一个分隔符和半个起始码（见文件开头）。 */
export function wire(frame) {
  const parts = [];
  for (const nal of frame) parts.push(START, nal);
  parts.push(Buffer.from([0, 0, 0, 1, 0x09, 0xf0, 0, 0, 1]));
  return Buffer.concat(parts);
}

/** 各帧该在什么时刻写（毫秒，从开始算起）：`loops` 遍连着放，两遍之间隔一个平常的帧间隔（间隔的中位数）。 */
export function schedule(arrivals, loops = 1, speed = 1) {
  const gaps = arrivals.slice(1).map((at, index) => at - arrivals[index]).sort((a, b) => a - b);
  const usual = gaps.length ? gaps[Math.floor(gaps.length / 2)] : 33;
  const length = (arrivals.at(-1) ?? 0) - (arrivals[0] ?? 0) + usual;
  const times = [];
  for (let loop = 0; loop < loops; loop++) {
    for (const at of arrivals) times.push((loop * length + at - arrivals[0]) / speed);
  }
  return times;
}

function selfTest() {
  const equal = (actual, expected, what) => {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw new Error(`${what}：得到 ${JSON.stringify(actual)}，该是 ${JSON.stringify(expected)}`);
    }
  };
  // 参数集两个、关键帧一片；一帧两片；补充信息 + 一帧；最后一帧。起始码三字节、四字节混着。
  const stream = Buffer.from([
    0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x68, 2, 0, 0, 1, 0x65, 0x88, 3,
    0, 0, 0, 1, 0x41, 0x9a, 4, 0, 0, 1, 0x41, 0x1a, 5,
    0, 0, 0, 1, 0x06, 6, 0, 0, 0, 1, 0x41, 0x9a, 7,
    0, 0, 1, 0x41, 0x9a, 8,
  ]);
  const nals = splitNALs(stream);
  equal(nals.map((nal) => [...nal]), [[0x67, 1], [0x68, 2], [0x65, 0x88, 3], [0x41, 0x9a, 4], [0x41, 0x1a, 5], [0x06, 6],
    [0x41, 0x9a, 7], [0x41, 0x9a, 8]], '切 NAL');
  const frames = groupFrames(nals);
  equal(frames.map((frame) => frame.map((nal) => nal[0] & 0x1f)), [[7, 8, 5], [1, 1], [6, 1], [1]], '归成帧');
  equal([...wire(frames[3])], [0, 0, 0, 1, 0x41, 0x9a, 8, 0, 0, 0, 1, 0x09, 0xf0, 0, 0, 1], '一帧写出去的字节');
  equal(schedule([0, 10, 30, 40], 1), [0, 10, 30, 40], '放一遍');
  equal(schedule([100, 110, 130, 140], 2), [0, 10, 30, 40, 50, 60, 80, 90], '放两遍：第二遍接在一个平常的间隔后面');
  equal(schedule([0, 10, 30, 40], 1, 2), [0, 5, 15, 20], '快一倍');
  equal(schedule([], 3), [], '空的');
  console.log('pace 自测：过');
}

async function main(argv) {
  if (argv.includes('--self-test')) return selfTest();
  const option = (name, fallback) => { const at = argv.indexOf(name); return at >= 0 ? Number(argv[at + 1]) : fallback; };
  const files = argv.filter((word, index) => !word.startsWith('--') && !(index > 0 && argv[index - 1].startsWith('--')));
  if (files.length !== 2) {
    console.error('用法：node Tools/browser-e2e/pace.mjs <码流.h264> <逐帧时刻.jsonl> [--loops N] [--speed 倍数]');
    process.exit(2);
  }
  const loops = option('--loops', 1), speed = option('--speed', 1);
  if (!(loops >= 1) || !(speed > 0)) { console.error('--loops 至少 1，--speed 要大于 0'); process.exit(2); }
  const frames = groupFrames(splitNALs(readFileSync(files[0])));
  const arrivals = readFileSync(files[1], 'utf8').split('\n').filter((line) => line.trim()).map((line) => JSON.parse(line).arrivedMs);
  if (arrivals.length !== frames.length || arrivals.some((at) => typeof at !== 'number')) {
    console.error(`对不上：码流里 ${frames.length} 帧，时刻表 ${arrivals.length} 行（每行都要有 arrivedMs）`);
    process.exit(2);
  }
  const first = frames[0].some((nal) => (nal[0] & 0x1f) === 5);
  if (!first) { console.error('码流开头不是关键帧：从头放浏览器解不了'); process.exit(2); }
  const times = schedule(arrivals, loops, speed);
  process.stdout.on('error', () => process.exit(0));  // 读的那一头先走了
  const started = performance.now();
  for (let index = 0; index < times.length; index++) {
    const wait = times[index] - (performance.now() - started);
    if (wait > 0) await new Promise((resolve) => setTimeout(resolve, wait));
    if (!process.stdout.write(wire(frames[index % frames.length]))) {
      await new Promise((resolve) => process.stdout.once('drain', resolve));
    }
  }
  console.error(`pace：${times.length} 帧写完了，用了 ${((performance.now() - started) / 1000).toFixed(1)} 秒`);
}

if (process.argv[1] && import.meta.url === new URL(`file://${process.argv[1]}`).href) {
  await main(process.argv.slice(2));
}
