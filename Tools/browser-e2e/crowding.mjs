// 这台机器这几秒里有多挤：本进程许用的那几个核上别的进程用掉了几成，和它们共用物理核的另一半有多忙。
//
// 要它的原因：真 Chrome 的几条看帧率的用例（demo-*、*-burst）量的是「浏览器来不来得及」。机器上别人正忙时
// 浏览器抢不到核，量出来的是机器，不是页面——demo-720p30-mse 在机器忙的时候上屏 26–27.6 帧（门槛 28），
// 闲的时候 30–31，同一份页面。这种时候报「失败」是误报，报「通过」也不对：报「没法判」，带上有多挤，等机器闲了
// 补跑。挤不挤只在用例**没过**的时候才用得上——过了就是过了。
//
// 量法（Linux，读 /proc；别的系统上量不了，`start()` 返回的那一位 `finish()` 给 null，用例照原来的判）：
// - 许用的核：/proc/self/status 的 Cpus_allowed_list（拿 taskset 限了核就是那几个；没限是全部）。
// - 这几个核上从开始到结束一共忙了多少（/proc/stat 逐核的数），减掉本进程和它起的所有进程（Chrome 的各个进程、
//   被测的服务、ffmpeg）自己用掉的，剩下的是别人的。
// - 和许用的核同一个物理核的另一半（超线程）要是不在许用的核里，另算它们有多忙：那一半忙着，这一半只剩六七成。
//
// 自测：node Tools/browser-e2e/crowding.mjs --self-test（门禁里的脚本用例会跑它）。
import { readFileSync, readdirSync } from 'node:fs';

/** 别人在许用的核上占到这么多，或者同一物理核的另一半忙到这么多，就算「挤」。 */
export const CROWDED = { others: 0.25, siblings: 0.5 };

/** `0-2,6,8-9` → [0, 1, 2, 6, 8, 9]。 */
export function parseCpuList(text) {
  const cores = [];
  for (const part of String(text).trim().split(',')) {
    if (!part) continue;
    const [first, last = first] = part.split('-').map(Number);
    if (!Number.isInteger(first) || !Number.isInteger(last) || last < first) throw new Error(`读不懂的核列表：${text}`);
    for (let core = first; core <= last; core++) cores.push(core);
  }
  return cores;
}

/** /proc/stat 的全文 → 每个核至今的 { busy, total }（单位是内核的节拍）。空闲和等磁盘不算忙。 */
export function parseStat(text) {
  const cores = new Map();
  for (const line of String(text).split('\n')) {
    const found = /^cpu(\d+)\s+(.*)$/.exec(line);
    if (!found) continue;
    // user nice system idle iowait irq softirq steal [guest guest_nice]：后两项已经算在 user / nice 里了。
    const fields = found[2].trim().split(/\s+/).slice(0, 8).map(Number);
    const total = fields.reduce((sum, value) => sum + value, 0);
    cores.set(Number(found[1]), { busy: total - fields[3] - (fields[4] || 0), total });
  }
  return cores;
}

/**
 * /proc/<pid>/stat 的全文 → { parent, ticks }。`ticks` 是它自己和它已经收了尸的子进程一共用掉的节拍
 * （utime + stime + cutime + cstime）。进程名里可以有空格和括号，所以从最后一个右括号往后数。
 */
export function parseProcessStat(text) {
  const rest = String(text).slice(String(text).lastIndexOf(')') + 2).trim().split(/\s+/);
  // rest[0] 是状态，rest[1] 是父进程号；utime 是整行的第 14 项，在这里是 rest[11]。
  const number = (index) => Number(rest[index]) || 0;
  return { parent: number(1), ticks: number(11) + number(12) + number(13) + number(14) };
}

/** `root` 和它起的所有进程（一层一层往下）各自用掉的节拍：进程号 → 节拍。`processes` 是 进程号 → { parent, ticks }。 */
export function family(processes, root) {
  const children = new Map();
  for (const [pid, { parent }] of processes) {
    if (!children.has(parent)) children.set(parent, []);
    children.get(parent).push(pid);
  }
  const ticks = new Map();
  const queue = [root];
  while (queue.length) {
    const pid = queue.shift();
    if (ticks.has(pid) || !processes.has(pid)) continue;
    ticks.set(pid, processes.get(pid).ticks);
    queue.push(...(children.get(pid) || []));
  }
  return ticks;
}

/**
 * 两次看之间有多挤。`before` / `after`：{ stat: parseStat 的结果, own: family 的结果 }；`allowed`：许用的核；
 * `siblings`：和它们同一物理核、又不在许用的核里的那几个。
 * 返回 { busy, own, others, siblings, crowded }，前四个是占这段时间里那几个核总量的几成（0–1）。
 */
export function crowding(before, after, allowed, siblings = []) {
  const spent = (cores) => {
    let busy = 0, total = 0;
    for (const core of cores) {
      const a = before.stat.get(core), b = after.stat.get(core);
      if (!a || !b) continue;
      busy += b.busy - a.busy;
      total += b.total - a.total;
    }
    return { busy, total };
  };
  const ours = spent(allowed);
  // 自己这一家用掉的：结束时还在的各算各的，减掉开始时就有的那些当时的数。中途退出的进程，它的数收尸时并进了
  // 父进程（父进程还在这一家里），所以开始时的数照减；没人收尸的那一种会少算一点，按 0 封底。
  let own = 0;
  for (const ticks of after.own.values()) own += ticks;
  for (const ticks of before.own.values()) own -= ticks;
  own = Math.max(0, own);
  const share = (value, total) => (total > 0 ? Math.min(1, Math.max(0, value / total)) : 0);
  const beside = spent(siblings);
  const result = {
    busy: share(ours.busy, ours.total),
    own: share(Math.min(own, ours.busy), ours.total),
    others: share(ours.busy - own, ours.total),
    siblings: share(beside.busy, beside.total),
  };
  result.crowded = result.others >= CROWDED.others || result.siblings >= CROWDED.siblings;
  return result;
}

/** 给人看的一句：`别人占了 46%、同一物理核的另一半忙 71%（核 0-2，自己用了 38%）`。 */
export function describe(result, allowed) {
  const percent = (value) => `${Math.round(value * 100)}%`;
  const list = allowed.length > 4 ? `${allowed.length} 个核` : `核 ${allowed.join(',')}`;
  return `别人占了 ${percent(result.others)}、同一物理核的另一半忙 ${percent(result.siblings)}（${list}，自己用了 ${percent(result.own)}）`;
}

function look(root) {
  const processes = new Map();
  for (const name of readdirSync('/proc')) {
    if (!/^\d+$/.test(name)) continue;
    try {
      processes.set(Number(name), parseProcessStat(readFileSync(`/proc/${name}/stat`, 'utf8')));
    } catch {
      // 正好退出了。
    }
  }
  return { stat: parseStat(readFileSync('/proc/stat', 'utf8')), own: family(processes, root) };
}

/** 开始量。返回的那一位 `finish()` 给出 { ...crowding 的结果, text }；这台机器上量不了（没有 /proc）给 null。 */
export function start(root = process.pid) {
  let allowed, siblings, before;
  try {
    allowed = parseCpuList(/^Cpus_allowed_list:\s*(\S+)/m.exec(readFileSync('/proc/self/status', 'utf8'))[1]);
    const beside = new Set();
    for (const core of allowed) {
      const list = readFileSync(`/sys/devices/system/cpu/cpu${core}/topology/thread_siblings_list`, 'utf8');
      for (const sibling of parseCpuList(list)) if (!allowed.includes(sibling)) beside.add(sibling);
    }
    siblings = [...beside].sort((a, b) => a - b);
    before = look(root);
  } catch {
    return { finish: () => null };
  }
  return {
    finish() {
      try {
        const result = crowding(before, look(root), allowed, siblings);
        return { ...result, text: describe(result, allowed) };
      } catch {
        return null;
      }
    },
  };
}

function selfTest() {
  const equal = (actual, expected, what) => {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw new Error(`${what}：得到 ${JSON.stringify(actual)}，该是 ${JSON.stringify(expected)}`);
    }
  };
  const close = (actual, expected, what) => {
    if (Math.abs(actual - expected) > 0.005) throw new Error(`${what}：得到 ${actual}，该是 ${expected}`);
  };
  equal(parseCpuList('0-2,6,8-9\n'), [0, 1, 2, 6, 8, 9], '核列表');
  equal(parseCpuList('5'), [5], '只有一个核');
  let refused = false;
  try { parseCpuList('2-x'); } catch { refused = true; }
  equal(refused, true, '读不懂的核列表要报错');

  const stat = (rows) => parseStat(['cpu  1 1 1 1 1 1 1 1 0 0',
    ...rows.map(([core, busy, idle, iowait = 0]) => `cpu${core} ${busy} 0 0 ${idle} ${iowait} 0 0 0 0 0`), 'intr 5'].join('\n'));
  equal([...stat([[0, 30, 70], [1, 10, 80, 10]])], [[0, { busy: 30, total: 100 }], [1, { busy: 10, total: 100 }]], '等磁盘不算忙');

  equal(parseProcessStat('4242 (chrome (renderer) x) S 77 4242 4242 0 -1 4194560 1 2 3 4 150 50 20 5 20 0 9 0'),
    { parent: 77, ticks: 225 }, '进程名里带空格和括号');

  const processes = new Map([[1, { parent: 0, ticks: 9 }], [10, { parent: 1, ticks: 100 }], [11, { parent: 10, ticks: 40 }],
    [12, { parent: 11, ticks: 7 }], [20, { parent: 1, ticks: 500 }]]);
  equal([...family(processes, 10)], [[10, 100], [11, 40], [12, 7]], '一家只算自己起的');

  // 三个核各 10 秒（1000 拍）：一共忙了 2400，自己这一家用了 1500 → 别人 900 / 3000 = 30%。另一半（核 6、7、8）忙 60%。
  const before = { stat: stat([[0, 0, 0], [1, 0, 0], [2, 0, 0], [6, 0, 0], [7, 0, 0], [8, 0, 0]]), own: new Map([[10, 100], [11, 40]]) };
  const after = {
    stat: stat([[0, 900, 100], [1, 800, 200], [2, 700, 300], [6, 600, 400], [7, 600, 400], [8, 600, 400]]),
    // 11 号中途退出了：它的数并进了 10 号；又新起了 13 号。
    own: new Map([[10, 100 + 40 + 1000 + 300], [13, 200]]),
  };
  const busy = crowding(before, after, [0, 1, 2], [6, 7, 8]);
  close(busy.busy, 0.8, '一共忙了几成');
  close(busy.own, 0.5, '自己用了几成');
  close(busy.others, 0.3, '别人占了几成');
  close(busy.siblings, 0.6, '另一半忙几成');
  equal(busy.crowded, true, '别人占三成算挤');
  equal(describe(busy, [0, 1, 2]), '别人占了 30%、同一物理核的另一半忙 60%（核 0,1,2，自己用了 50%）', '给人看的一句');

  // 闲的机器：忙的都是自己。
  const quiet = crowding(
    { stat: stat([[0, 0, 0], [6, 0, 0]]), own: new Map([[10, 0]]) },
    { stat: stat([[0, 620, 380], [6, 50, 950]]), own: new Map([[10, 600]]) }, [0], [6]);
  close(quiet.others, 0.02, '闲的时候别人占的');
  equal(quiet.crowded, false, '闲的不算挤');
  // 只是另一半忙：也算挤。
  const beside = crowding(
    { stat: stat([[0, 0, 0], [6, 0, 0]]), own: new Map([[10, 0]]) },
    { stat: stat([[0, 600, 400], [6, 700, 300]]), own: new Map([[10, 600]]) }, [0], [6]);
  equal([beside.others < 0.01, beside.crowded], [true, true], '另一半忙到七成算挤');
  // 没限核（另一半也在许用的核里）：没有「另一半」，只看别人占的。
  const everywhere = crowding(
    { stat: stat([[0, 0, 0], [1, 0, 0]]), own: new Map([[10, 0]]) },
    { stat: stat([[0, 500, 500], [1, 500, 500]]), own: new Map([[10, 900]]) }, [0, 1], []);
  close(everywhere.others, 0.05, '没限核时别人占的');
  equal([everywhere.siblings, everywhere.crowded], [0, false], '没限核时没有另一半');
  // 自己这一家的数对不上（没人收尸的子进程）：按 0 封底，不出负数。
  const lost = crowding(
    { stat: stat([[0, 0, 0]]), own: new Map([[10, 0], [11, 400]]) },
    { stat: stat([[0, 300, 700]]), own: new Map([[10, 100]]) }, [0], []);
  equal([lost.own, lost.others > 0.29], [0, true], '对不上时自己按 0 算');

  const live = start();
  const result = live.finish();
  if (result !== null) {
    for (const key of ['busy', 'own', 'others', 'siblings']) {
      if (!(result[key] >= 0 && result[key] <= 1)) throw new Error(`现量的 ${key} 不在 0–1 里：${result[key]}`);
    }
  }
  console.log(`crowding 自测：过（这台机器上${result === null ? '量不了' : `现量得到「${result.text}」`}）`);
}

if (process.argv[1] && import.meta.url === new URL(`file://${process.argv[1]}`).href && process.argv.includes('--self-test')) {
  selfTest();
}
