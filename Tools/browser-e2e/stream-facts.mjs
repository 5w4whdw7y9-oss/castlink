// 读 watch.mjs --record 存下来的那份文件（页面从接收端收到的二进制消息），说出这条码流的事实：
// 参数集里写了什么（规格、级别、参考帧数、有没有声明「不重排」）、每一帧是哪一种片、帧是怎么一阵一阵来的、
// 编码器把画面压得多狠（每片起始的量化参数 QP）。还可以把它摊成一条 Annex B 的 .h264 和一份逐帧的时刻表，
// 回放、对照用。
//
// 用法：
//   node Tools/browser-e2e/stream-facts.mjs <录下的文件> [--h264 <输出.h264>] [--frames <输出.jsonl>] [--rate]
//
// `--rate`：再按半秒一段列出来了几帧、合多少 Mbps、QP 的中位——看「画面一动就糊、停下来多久变清楚」。
//
// 两条解码路径的消息都认：MSE 那一路（4 = 初始化段，5 / 6 = 一帧一个片段；不安全来源上的页面走这一路）和
// WebCodecs 那一路（1 / 2 = 一帧 Annex B，参数集带在关键帧里；经本机地址打开的页面走这一路，比如
// watch.mjs --silent-at）。声音（3）只数：哪一路、采样率、声道、多少包、合多少秒。
import { readFileSync, writeFileSync } from 'node:fs';

const args = process.argv.slice(2);
const path = args.find((a) => !a.startsWith('--') && args[args.indexOf(a) - 1] !== '--h264' && args[args.indexOf(a) - 1] !== '--frames');
const option = (name) => { const at = args.indexOf(`--${name}`); return at >= 0 ? args[at + 1] : ''; };
if (!path) {
  console.error('用法：node Tools/browser-e2e/stream-facts.mjs <录下的文件> [--h264 <输出.h264>] [--frames <输出.jsonl>] [--rate]');
  process.exit(2);
}

/** 去掉防竞争字节之后按位读（指数哥伦布码在内）。 */
class Bits {
  constructor(nalPayload) {
    const out = [];
    for (let i = 0; i < nalPayload.length; i++) {
      if (i >= 2 && nalPayload[i] === 3 && nalPayload[i - 1] === 0 && nalPayload[i - 2] === 0) continue;
      out.push(nalPayload[i]);
    }
    this.bytes = out; this.at = 0;
  }
  bit() {
    const byte = this.bytes[this.at >> 3];
    if (byte === undefined) throw new Error('读过头了');
    const value = (byte >> (7 - (this.at & 7))) & 1;
    this.at += 1;
    return value;
  }
  u(count) { let value = 0; for (let i = 0; i < count; i++) value = value * 2 + this.bit(); return value; }
  ue() { let zeros = 0; while (this.bit() === 0) zeros += 1; return zeros === 0 ? 0 : (2 ** zeros - 1) + this.u(zeros); }
  se() { const k = this.ue(); return k % 2 ? (k + 1) / 2 : -k / 2; }
}

function skipScalingList(bits, size) {
  let last = 8, next = 8;
  for (let j = 0; j < size; j++) {
    if (next !== 0) next = (last + bits.se() + 256) % 256;
    last = next === 0 ? last : next;
  }
}

/** H.264 序列参数集里和「解码器会不会攒帧」有关的那几项（ITU-T H.264 7.3.2.1.1、附录 E.1.1）。 */
function readSPS(nal) {
  const bits = new Bits(nal.subarray(1));
  const sps = { bytes: nal.length };
  sps.profile = bits.u(8); sps.constraints = bits.u(8); sps.level = bits.u(8);
  sps.id = bits.ue();
  sps.chroma = 1; sps.separatePlanes = 0; sps.deltaPocAlwaysZero = 0;
  if ([100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].includes(sps.profile)) {
    sps.chroma = bits.ue();
    if (sps.chroma === 3) sps.separatePlanes = bits.bit();
    bits.ue(); bits.ue(); bits.bit();
    if (bits.bit()) for (let i = 0; i < (sps.chroma !== 3 ? 8 : 12); i++) if (bits.bit()) skipScalingList(bits, i < 6 ? 16 : 64);
  }
  sps.log2MaxFrameNum = bits.ue() + 4;
  sps.pocType = bits.ue();
  if (sps.pocType === 0) sps.log2MaxPocLsb = bits.ue() + 4;
  else if (sps.pocType === 1) {
    sps.deltaPocAlwaysZero = bits.bit(); bits.se(); bits.se();
    const cycle = bits.ue();
    for (let i = 0; i < cycle; i++) bits.se();
  }
  sps.refFrames = bits.ue();
  bits.bit();
  const widthMbs = bits.ue() + 1, heightUnits = bits.ue() + 1;
  sps.frameMbsOnly = bits.bit();
  if (!sps.frameMbsOnly) bits.bit();
  bits.bit();
  let crop = [0, 0, 0, 0];
  if (bits.bit()) crop = [bits.ue(), bits.ue(), bits.ue(), bits.ue()];
  const unitX = sps.chroma === 0 || sps.chroma === 3 ? 1 : 2;
  const unitY = (sps.chroma === 1 ? 2 : 1) * (2 - sps.frameMbsOnly);
  sps.width = widthMbs * 16 - (crop[0] + crop[1]) * unitX;
  sps.height = heightUnits * 16 * (2 - sps.frameMbsOnly) - (crop[2] + crop[3]) * unitY;
  sps.vui = bits.bit();
  sps.reorder = null; sps.decBuffering = null; sps.timing = null; sps.colour = null;
  if (sps.vui) {
    if (bits.bit()) { if (bits.u(8) === 255) bits.u(32); }
    if (bits.bit()) bits.bit();
    if (bits.bit()) {
      bits.u(3); const fullRange = bits.bit();
      if (bits.bit()) sps.colour = { primaries: bits.u(8), transfer: bits.u(8), matrix: bits.u(8), fullRange };
      else sps.colour = { fullRange };
    }
    if (bits.bit()) { bits.ue(); bits.ue(); }
    if (bits.bit()) { const units = bits.u(32), scale = bits.u(32), fixed = bits.bit(); sps.timing = { units, scale, fixed }; }
    const hrd = () => {
      const count = bits.ue() + 1; bits.u(8);
      for (let i = 0; i < count; i++) { bits.ue(); bits.ue(); bits.bit(); }
      bits.u(20);
    };
    const nalHrd = bits.bit(); if (nalHrd) hrd();
    const vclHrd = bits.bit(); if (vclHrd) hrd();
    if (nalHrd || vclHrd) bits.bit();
    bits.bit();
    sps.restriction = bits.bit();
    if (sps.restriction) {
      bits.bit(); bits.ue(); bits.ue(); bits.ue(); bits.ue();
      sps.reorder = bits.ue(); sps.decBuffering = bits.ue();
    }
  }
  return sps;
}

/** 图像参数集里读切片头用得着的那几项（ITU-T H.264 7.3.2.2）。带切片组的不认。 */
function readPPS(nal) {
  const bits = new Bits(nal.subarray(1));
  const pps = { id: bits.ue(), sps: bits.ue(), cabac: bits.bit(), bottomPoc: bits.bit() };
  if (bits.ue() !== 0) throw new Error('带切片组');
  pps.refs0 = bits.ue() + 1; pps.refs1 = bits.ue() + 1;
  pps.weighted = bits.bit(); pps.bipred = bits.u(2);
  pps.initQP = 26 + bits.se();
  bits.se(); bits.se(); bits.bit(); bits.bit();
  pps.redundant = bits.bit();
  return pps;
}

const SLICE = ['P', 'B', 'I', 'SP', 'SI'];
/**
 * 切片头（ITU-T H.264 7.3.3）：是哪一种片，和这一片起始的量化参数 QP = 26 + pic_init_qp_minus26 +
 * slice_qp_delta。QP 是编码器给这一片定的起点（宏块里还能微调，要把整帧解开才知道），用来看「压得多狠」：
 * 数越小画面越细。对应的参数集没见过、或者头读不下去，QP 是 null。
 */
function readSlice(nal, spsByID, ppsByID) {
  const bits = new Bits(nal.subarray(1, 96));
  bits.ue();
  const kind = bits.ue() % 5;
  const slice = { type: SLICE[kind], qp: null };
  try {
    const pps = ppsByID.get(bits.ue()), sps = pps && spsByID.get(pps.sps);
    if (!sps) return slice;
    const idr = (nal[0] & 0x1f) === 5, reference = (nal[0] >> 5) & 3, isP = kind === 0 || kind === 3, isB = kind === 1;
    if (sps.separatePlanes) bits.u(2);
    bits.u(sps.log2MaxFrameNum);
    let field = 0;
    if (!sps.frameMbsOnly) { field = bits.bit(); if (field) bits.bit(); }
    if (idr) bits.ue();
    if (sps.pocType === 0) { bits.u(sps.log2MaxPocLsb); if (pps.bottomPoc && !field) bits.se(); }
    else if (sps.pocType === 1 && !sps.deltaPocAlwaysZero) { bits.se(); if (pps.bottomPoc && !field) bits.se(); }
    if (pps.redundant) bits.ue();
    let refs0 = pps.refs0, refs1 = pps.refs1;
    if (isB) bits.bit();
    if ((isP || isB) && bits.bit()) { refs0 = bits.ue() + 1; if (isB) refs1 = bits.ue() + 1; }
    const reorder = () => { if (bits.bit()) while (bits.ue() !== 3) bits.ue(); };
    if (isP || isB) { reorder(); if (isB) reorder(); }
    if ((pps.weighted && isP) || (pps.bipred === 1 && isB)) {
      const chroma = sps.chroma !== 0 && !sps.separatePlanes;
      bits.ue(); if (chroma) bits.ue();
      const weights = (count) => {
        for (let i = 0; i < count; i++) {
          if (bits.bit()) { bits.se(); bits.se(); }
          if (chroma && bits.bit()) { bits.se(); bits.se(); bits.se(); bits.se(); }
        }
      };
      weights(refs0); if (isB) weights(refs1);
    }
    if (reference) {
      if (idr) bits.u(2);
      else if (bits.bit()) {
        for (let op = bits.ue(); op !== 0; op = bits.ue()) {
          if (op === 1 || op === 3) bits.ue();
          if (op === 2) bits.ue();
          if (op === 3 || op === 6) bits.ue();
          if (op === 4) bits.ue();
        }
      }
    }
    if (pps.cabac && (isP || isB)) bits.ue();
    slice.qp = pps.initQP + bits.se();
  } catch (error) { /* 头读不下去：只报片的种类 */ }
  return slice;
}

/** 顺着 MP4 的盒子往下找：返回第一个叫这个名字的盒子的内容。 */
function box(buffer, ...names) {
  let scope = buffer;
  for (const name of names) {
    let at = 0, found = null;
    while (at + 8 <= scope.length) {
      const size = scope.readUInt32BE(at), type = scope.toString('latin1', at + 4, at + 8);
      if (size < 8) break;
      if (type === name) { found = scope.subarray(at + 8, at + size); break; }
      at += size;
    }
    if (!found) return null;
    scope = found;
  }
  return scope;
}

/** 一段 Annex B 里的各个单元：按起始码（00 00 01，前面可以多带零）切开，起始码本身不要。 */
function splitAnnexB(buffer) {
  const units = [];
  let start = -1;
  for (let i = 0; i + 3 <= buffer.length; i++) {
    if (buffer[i] !== 0 || buffer[i + 1] !== 0 || buffer[i + 2] !== 1) continue;
    if (start >= 0) {
      let end = i;
      while (end > start && buffer[end - 1] === 0) end -= 1;
      units.push(buffer.subarray(start, end));
    }
    start = i + 3;
    i += 2;
  }
  if (start >= 0 && start < buffer.length) units.push(buffer.subarray(start));
  return units;
}

const file = readFileSync(path);
const messages = [];
for (let at = 0; at + 12 <= file.length;) {
  const length = file.readUInt32BE(at), arrived = file.readDoubleBE(at + 4);
  messages.push({ arrived, data: file.subarray(at + 12, at + 12 + length) });
  at += 12 + length;
}

const annexB = [];
const frames = [];
const parameterSets = [];
// 读切片头要对着它用的那份参数集：按码流里出现的先后记着最新的。
const spsByID = new Map(), ppsByID = new Map();
const learn = (unit) => {
  try {
    if ((unit[0] & 0x1f) === 7) { const sps = readSPS(unit); spsByID.set(sps.id, sps); }
    if ((unit[0] & 0x1f) === 8) { const pps = readPPS(unit); ppsByID.set(pps.id, pps); }
  } catch (error) { /* 读不了的参数集：用它的片就没有 QP */ }
};
const addSlice = (frame, unit) => {
  const slice = readSlice(unit, spsByID, ppsByID);
  frame.slices.push(slice.type);
  if (slice.qp !== null) frame.qps.push(slice.qp);
};
const sound = new Map();
let others = 0;
let lastInBand = '';
for (const message of messages) {
  const op = message.data[0];
  if (op === 1 || op === 2) {
    // WebCodecs 那一路：8 字节时刻，后面是一帧 Annex B。
    if (message.data.length < 10) { others += 1; continue; }
    const payload = message.data.subarray(9);
    const frame = {
      arrived: message.arrived, stampMicros: Number(message.data.readBigUInt64BE(1)), key: op === 1,
      bytes: payload.length, units: [], slices: [], qps: [],
    };
    const sets = { arrived: message.arrived, sps: [], pps: [], inBand: true };
    for (const unit of splitAnnexB(payload)) {
      const kind = unit[0] & 0x1f;
      frame.units.push(kind);
      if (kind === 7 || kind === 8) learn(unit);
      if (kind === 1 || kind === 5) addSlice(frame, unit);
      if (kind === 7) sets.sps.push(unit);
      if (kind === 8) sets.pps.push(unit);
      annexB.push(Buffer.from([0, 0, 0, 1]), unit);
    }
    // 关键帧里带的参数集：和上一份不一样才算新的一份。
    const signature = [...sets.sps, ...sets.pps].map((unit) => unit.toString('hex')).join(' ');
    if (signature && signature !== lastInBand) { lastInBand = signature; parameterSets.push(sets); }
    frames.push(frame);
  } else if (op === 3) {
    if (message.data.length < 15) { others += 1; continue; }
    const rate = message.data.readUInt32BE(9), channels = message.data[13], stream = message.data[14];
    const key = `${stream} ${rate} ${channels}`;
    const entry = sound.get(key) || { stream, rate, channels, packets: 0, samples: 0, first: message.arrived, last: message.arrived };
    entry.packets += 1;
    entry.samples += channels ? (message.data.length - 15) / (2 * channels) : 0;
    entry.last = message.arrived;
    sound.set(key, entry);
  } else if (op === 4) {
    const stsd = box(message.data.subarray(1), 'moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd');
    const at = stsd ? stsd.indexOf('avcC', 0, 'latin1') : -1;
    if (at < 0) { parameterSets.push({ error: '初始化段里没找到 avcC' }); continue; }
    const avcC = stsd.subarray(at + 4);
    let cursor = 6;
    const sets = { arrived: message.arrived, sps: [], pps: [] };
    for (let n = avcC[5] & 0x1f; n > 0; n--) { const size = avcC.readUInt16BE(cursor); sets.sps.push(avcC.subarray(cursor + 2, cursor + 2 + size)); cursor += 2 + size; }
    for (let n = avcC[cursor++]; n > 0; n--) { const size = avcC.readUInt16BE(cursor); sets.pps.push(avcC.subarray(cursor + 2, cursor + 2 + size)); cursor += 2 + size; }
    parameterSets.push(sets);
    for (const unit of [...sets.sps, ...sets.pps]) { learn(unit); annexB.push(Buffer.from([0, 0, 0, 1]), unit); }
  } else if (op === 5 || op === 6) {
    const stamp = Number(message.data.readBigUInt64BE(1));
    const mdat = box(message.data.subarray(9), 'mdat');
    if (!mdat) { others += 1; continue; }
    const frame = { arrived: message.arrived, stampMicros: stamp, key: op === 5, bytes: mdat.length, units: [], slices: [], qps: [] };
    for (let at = 0; at + 4 <= mdat.length;) {
      const size = mdat.readUInt32BE(at), unit = mdat.subarray(at + 4, at + 4 + size);
      const kind = unit[0] & 0x1f;
      frame.units.push(kind);
      if (kind === 7 || kind === 8) learn(unit);
      if (kind === 1 || kind === 5) addSlice(frame, unit);
      annexB.push(Buffer.from([0, 0, 0, 1]), unit);
      at += 4 + size;
    }
    frames.push(frame);
  } else {
    others += 1;
  }
}

const soundPackets = [...sound.values()].reduce((sum, entry) => sum + entry.packets, 0);
console.log(
  `消息 ${messages.length} 条：参数集 ${parameterSets.length} 份` +
  `（${parameterSets.some((sets) => sets.inBand) ? '带在关键帧里的' : '初始化段里的'}）、` +
  `画面 ${frames.length} 帧、声音 ${soundPackets} 包、别的 ${others} 条`);
for (const [index, sets] of parameterSets.entries()) {
  if (sets.error) { console.log(`参数集 ${index + 1}：${sets.error}`); continue; }
  for (const nal of sets.sps) {
    let sps;
    try { sps = readSPS(nal); } catch (error) { console.log(`参数集 ${index + 1}：SPS 读不了（${error.message}）：${nal.toString('hex')}`); continue; }
    console.log(
      `参数集 ${index + 1}：SPS ${sps.bytes} 字节 ${nal.toString('hex')}\n` +
      `  规格 ${sps.profile}、约束位 0x${sps.constraints.toString(16)}、级别 ${sps.level}、${sps.width}x${sps.height}、参考帧 ${sps.refFrames}、显示顺序的写法 ${sps.pocType}\n` +
      `  附带信息（VUI）：${sps.vui ? '有' : '没有'}` +
      (sps.vui ? `；色彩 ${sps.colour ? JSON.stringify(sps.colour) : '没写'}；帧率 ${sps.timing ? `${sps.timing.scale}/${sps.timing.units * 2}${sps.timing.fixed ? '（固定）' : ''}` : '没写'}` : '') + '\n' +
      `  「不重排」的声明：${sps.reorder === null ? '没有——解码器可以按最保守的情况先攒帧再出画' : `有，最多为重排攒 ${sps.reorder} 帧，解码缓冲 ${sps.decBuffering} 帧`}`);
  }
  for (const nal of sets.pps) console.log(`  PPS ${nal.length} 字节 ${nal.toString('hex')}`);
}
if (frames.length) {
  const types = {};
  for (const frame of frames) for (const type of frame.slices) types[type] = (types[type] || 0) + 1;
  const sliceCounts = {};
  for (const frame of frames) sliceCounts[frame.slices.length] = (sliceCounts[frame.slices.length] || 0) + 1;
  const kinds = {};
  for (const frame of frames) for (const kind of frame.units) kinds[kind] = (kinds[kind] || 0) + 1;
  const first = frames[0], last = frames[frames.length - 1];
  const spanStamp = (last.stampMicros - first.stampMicros) / 1e6, spanArrived = (last.arrived - first.arrived) / 1e3;
  console.log(
    `画面：${frames.length} 帧，关键帧 ${frames.filter((f) => f.key).length} 个；片的种类 ${JSON.stringify(types)}；` +
    `每帧几片 ${JSON.stringify(sliceCounts)}；单元种类 ${JSON.stringify(kinds)}`);
  console.log(
    `时刻：码流里的时刻跨 ${spanStamp.toFixed(2)} 秒，到达跨 ${spanArrived.toFixed(2)} 秒；` +
    `最大的一帧 ${Math.max(...frames.map((f) => f.bytes))} 字节，合计 ${frames.reduce((sum, f) => sum + f.bytes, 0)} 字节`);
  // 码流里的时刻要是几乎不动（WebCodecs 那一路上，接收端交出来的帧不带真的时刻，录到的全是 0 或 1），
  // 就拿到达的时刻来看帧是怎么一阵一阵来的。
  const stamped = spanStamp > spanArrived / 10;
  const when = (frame) => (stamped ? frame.stampMicros / 1000 : frame.arrived);
  let backwards = 0;
  const gaps = [];
  for (let i = 1; i < frames.length; i++) {
    const gap = when(frames[i]) - when(frames[i - 1]);
    if (gap < 0) backwards += 1;
    gaps.push(gap);
  }
  const bucket = (limit) => gaps.filter((gap) => gap <= limit).length;
  if (!stamped) console.log('码流里的时刻几乎不动（这一路上帧不带真的时刻）：下面按到达的时刻算。');
  if (gaps.length) {
    console.log(
      `相邻两帧${stamped ? '在码流里' : '到达'}隔多久：≤17 毫秒 ${bucket(17)}，≤34 毫秒 ${bucket(34) - bucket(17)}，≤100 毫秒 ${bucket(100) - bucket(34)}，` +
      `≤1 秒 ${bucket(1000) - bucket(100)}，>1 秒 ${gaps.length - bucket(1000)}（最长 ${(Math.max(...gaps) / 1000).toFixed(2)} 秒）；时刻往回走 ${backwards} 次`);
  }
  if (stamped) {
    const lateness = frames.map((f) => (f.arrived - first.arrived) - (f.stampMicros - first.stampMicros) / 1000);
    const sorted = [...lateness].sort((a, b) => a - b);
    console.log(
      `到达比码流里的时刻晚多少（以第一帧为零点）：中位 ${sorted[sorted.length >> 1].toFixed(0)} 毫秒，` +
      `九成以内 ${sorted[Math.floor(sorted.length * 0.9)].toFixed(0)} 毫秒，最晚 ${sorted[sorted.length - 1].toFixed(0)} 毫秒，最早 ${sorted[0].toFixed(0)} 毫秒`);
  }
}
// 压得多狠：每帧取它第一片的 QP。
const measured = frames.filter((frame) => frame.qps.length);
if (measured.length) {
  const sorted = measured.map((frame) => frame.qps[0]).sort((a, b) => a - b);
  const at = (share) => sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * share))];
  const share = (test) => Math.round(100 * sorted.filter(test).length / sorted.length);
  console.log(
    `量化参数（每帧第一片起始的 QP，越小压得越轻；20 上下看不出压缩的痕迹，30 往上字的边开始发虚）：` +
    `最小 ${sorted[0]}，中位 ${at(0.5)}，九成以内 ${at(0.9)}，最大 ${sorted[sorted.length - 1]}；` +
    `不超过 14 的帧占 ${share((qp) => qp <= 14)}%，31 以上的占 ${share((qp) => qp >= 31)}%` +
    (measured.length < frames.length ? `（${frames.length - measured.length} 帧的切片头没读出来）` : ''));
}
// 开头之后又来了哪些关键帧：离上一个多少帧、它前面那一帧压得多细。手机不要就不出关键帧，所以每一个都是谁要来的
// （新观众、丢过帧重新接上、MSE 观众定时要的、页面自己要的）；前一帧 QP 很小的那些，就是让压细了的画面又糊了一下的。
const keyframes = frames.map((frame, index) => (frame.key ? index : -1)).filter((index) => index >= 0);
if (keyframes.length > 1) {
  const later = keyframes.slice(1).map((at, n) => {
    const before = frames[at - 1];
    return `第 ${at} 帧（离上一个 ${at - keyframes[n]} 帧${before.qps.length ? `，前一帧 QP ${before.qps[0]}` : ''}）`;
  });
  console.log(`开头之后的关键帧 ${later.length} 个：${later.join('、')}`);
}
if (args.includes('--rate') && frames.length) {
  // 半秒一段：来了几帧、合多少 Mbps、QP 的中位。按到达的时刻分（网络把帧攒成一阵一阵的时候，段与段之间会有出入）。
  const WINDOW = 0.5, segments = new Map();
  for (const frame of frames) {
    const index = Math.floor((frame.arrived - frames[0].arrived) / 1000 / WINDOW);
    const segment = segments.get(index) || { frames: 0, bytes: 0, qps: [] };
    segment.frames += 1; segment.bytes += frame.bytes;
    if (frame.qps.length) segment.qps.push(frame.qps[0]);
    segments.set(index, segment);
  }
  for (const index of [...segments.keys()].sort((a, b) => a - b)) {
    const segment = segments.get(index), qps = segment.qps.sort((a, b) => a - b);
    console.log(
      `  ${(index * WINDOW).toFixed(1).padStart(6)} 秒：${String(segment.frames).padStart(3)} 帧，` +
      `${(segment.bytes * 8 / WINDOW / 1e6).toFixed(2).padStart(5)} Mbps，每帧 ${(segment.bytes / segment.frames / 1024).toFixed(1).padStart(5)} KB` +
      (qps.length ? `，QP ${qps[0]}–${qps[qps.length - 1]}（中位 ${qps[qps.length >> 1]}）` : ''));
  }
}
for (const entry of sound.values()) {
  const played = entry.samples / entry.rate, span = (entry.last - entry.first) / 1000;
  console.log(
    `声音：第 ${entry.stream} 路，${entry.rate} Hz ${entry.channels} 声道，${entry.packets} 包，合 ${played.toFixed(2)} 秒的声音；` +
    `到达跨 ${span.toFixed(2)} 秒` + (span > 1 ? `（每秒 ${(entry.packets / span).toFixed(1)} 包）` : ''));
}
if (option('h264')) { writeFileSync(option('h264'), Buffer.concat(annexB)); console.log(`Annex B：${option('h264')}`); }
if (option('frames')) {
  writeFileSync(option('frames'), frames.map((f) => JSON.stringify({
    stampMicros: f.stampMicros, arrivedMs: Math.round(f.arrived - frames[0].arrived), key: f.key, bytes: f.bytes, slices: f.slices.join(''),
    qp: f.qps.length ? f.qps[0] : null,
  })).join('\n') + '\n');
  console.log(`逐帧：${option('frames')}`);
}
