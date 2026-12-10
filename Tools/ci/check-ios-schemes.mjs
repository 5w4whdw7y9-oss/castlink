// 检查 CI 的 iOS 编译列表有没有漏。
//
// build-ios 作业按产品（scheme）逐个编，新加一个 target 而忘了把它（或依赖它的产品）加进列表，
// 它在 iOS 上就一直没人编——AppleMedia 和 ScreenMirror 就这样漏过。这个脚本读 ci.yml 里的列表，
// 算出这些产品的依赖闭包，要求它盖住包里全部库 target；确实不该在 iOS 上编的写在 EXEMPT 里并说明理由。
//
// 用法（仓库根目录）：node Tools/ci/check-ios-schemes.mjs        需要 swift 在 PATH 里
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const EXEMPT = {
  PortContracts: '端口契约是测试支撑，不进 App，也没有对应的产品',
};

const workflow = fs.readFileSync('.github/workflows/ci.yml', 'utf8');
const loop = /for scheme in ([\s\S]*?); do/.exec(workflow);
if (!loop) {
  console.error('ci.yml 里找不到 `for scheme in …; do`：build-ios 的写法变了，这个检查要跟着改');
  process.exit(2);
}
const schemes = loop[1].replace(/\\\n/g, ' ').split(/\s+/).filter(Boolean);

const description = JSON.parse(
  execFileSync('swift', ['package', 'describe', '--type', 'json'], { encoding: 'utf8', maxBuffer: 64 << 20 }));
const targets = new Map(description.targets.map((target) => [target.name, target]));
const products = new Map(description.products.map((product) => [product.name, product.targets]));

const problems = [];
const covered = new Set();
const pending = [];
for (const scheme of schemes) {
  if (!products.has(scheme)) problems.push(`列表里的 ${scheme} 不是这个包的产品（xcodebuild 不会有这个 scheme）`);
  else pending.push(...products.get(scheme));
}
while (pending.length) {
  const name = pending.pop();
  if (covered.has(name) || !targets.has(name)) continue;
  covered.add(name);
  pending.push(...(targets.get(name).target_dependencies ?? []));
}

const libraries = description.targets.filter((target) => target.type === 'library').map((target) => target.name);
for (const name of libraries) {
  if (!covered.has(name) && !(name in EXEMPT)) {
    problems.push(`${name} 没有被任何一个 scheme 编到：把它（或依赖它的产品）加进 ci.yml 的列表，或者在 EXEMPT 里写明为什么不编`);
  }
}
for (const name of Object.keys(EXEMPT)) {
  if (!targets.has(name)) problems.push(`EXEMPT 里的 ${name} 已经不是包里的 target，删掉这一条`);
  else if (covered.has(name)) problems.push(`EXEMPT 里的 ${name} 其实已经被编到了，删掉这一条`);
}

console.log(`build-ios 的 ${schemes.length} 个 scheme 覆盖 ${libraries.filter((name) => covered.has(name)).length} / ${libraries.length} 个库 target；`
  + `明列不编的：${Object.keys(EXEMPT).join('、')}`);
if (problems.length) {
  for (const problem of problems) console.error(`✗ ${problem}`);
  process.exit(1);
}
