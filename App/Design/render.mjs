// 把 App/Design 里的图标 SVG 渲染成资源目录要的 PNG（1024×1024），并出一张各尺寸的预览图。
// 用法：node App/Design/render.mjs [预览图输出目录]
// 不依赖额外的包：用无头 Chrome 渲染（复用 Tools/browser-e2e/cdp.mjs）。改了 SVG 就重跑，PNG 一并提交。
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { launchChrome, sleep } from '../../Tools/browser-e2e/cdp.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const iconSet = join(here, '..', 'CastLinkApp', 'Assets.xcassets', 'AppIcon.appiconset');
const previewDir = process.argv[2] ?? join(tmpdir(), 'castlink-icon-preview');
mkdirSync(previewDir, { recursive: true });

// 深色与着色两种外观（iOS 18 起）背景透明，由系统垫底色；默认外观不透明。
const variants = [
  { svg: 'AppIcon.svg', png: 'AppIcon.png', transparent: false },
  { svg: 'AppIcon-Dark.svg', png: 'AppIcon-Dark.png', transparent: true },
  { svg: 'AppIcon-Tinted.svg', png: 'AppIcon-Tinted.png', transparent: true },
];

const svgData = (name) => `data:image/svg+xml;base64,${readFileSync(join(here, name)).toString('base64')}`;

const chrome = await launchChrome({ port: Number(process.env.CDP_PORT ?? 9335) });
try {
  const page = await chrome.newPage();
  const capture = async (html, width, height, transparent) => {
    await page.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    await page.send('Emulation.setDefaultBackgroundColorOverride', transparent ? { color: { r: 0, g: 0, b: 0, a: 0 } } : {});
    await page.goto(`data:text/html;base64,${Buffer.from(html).toString('base64')}`);
    await page.waitFor(`[...document.images].every((i) => i.complete && i.naturalWidth > 0)`, { what: '图片载入' });
    await sleep(100);
    const shot = await page.send('Page.captureScreenshot', { format: 'png', clip: { x: 0, y: 0, width, height, scale: 1 } });
    return Buffer.from(shot.data, 'base64');
  };

  for (const v of variants) {
    const html = `<!doctype html><style>html,body{margin:0;background:transparent}img{display:block;width:1024px;height:1024px}</style><img src="${svgData(v.svg)}">`;
    writeFileSync(join(iconSet, v.png), await capture(html, 1024, 1024, v.transparent));
    console.log(`✓ ${v.png}`);
  }

  // 预览：icon-sizes.json 里 iPhone 的各个尺寸，套上近似的圆角遮罩，放在浅色和深色墙纸上。
  const sizes = JSON.parse(readFileSync(join(here, 'icon-sizes.json'), 'utf8')).derived.filter((s) => s.idiom === 'iphone');
  const tile = (src, s, dark) => `<figure><img src="${src}" style="width:${s.px}px;height:${s.px}px;border-radius:${s.px * 0.2237}px;${dark ? 'background:radial-gradient(circle at 30% 20%,#3a3a3c,#1c1c1e)' : ''}"><figcaption>${s.use} ${s.pt}pt@${s.scale}x</figcaption></figure>`;
  const row = (label, src, dark) => `<section class="${dark ? 'dark' : ''}"><h2>${label}</h2><div>${sizes.map((s) => tile(src, s, dark)).join('')}</div></section>`;
  const preview = `<!doctype html><meta charset="utf-8"><style>
    body{margin:0;font:13px -apple-system,system-ui,sans-serif}section{padding:20px 24px;background:linear-gradient(135deg,#e9eef7,#cfd9ea)}
    section.dark{background:linear-gradient(135deg,#1b1d22,#05060a);color:#ddd}h2{margin:0 0 12px;font-size:14px}
    section>div{display:flex;align-items:flex-end;gap:22px}figure{margin:0;text-align:center}figcaption{margin-top:6px;opacity:.7}img{display:block}</style>
    ${row('默认外观（浅色墙纸）', svgData('AppIcon.svg'), false)}${row('默认外观（深色墙纸）', svgData('AppIcon.svg'), true)}
    ${row('深色外观（iOS 18，系统垫深色底）', svgData('AppIcon-Dark.svg'), true)}${row('着色外观（iOS 18，系统按主题色上色）', svgData('AppIcon-Tinted.svg'), true)}`;
  writeFileSync(join(previewDir, 'icon-preview.png'), await capture(preview, 1180, 4 * 280, false));
  console.log(`✓ 预览：${join(previewDir, 'icon-preview.png')}`);
  await page.close();
} finally {
  await chrome.close();
}
