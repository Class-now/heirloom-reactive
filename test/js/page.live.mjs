// docs/index.html を本物の Sepolia・Lasna の RPC で開いて確かめる（headless の Chromium）。
// 使い方: node test/js/page.live.mjs [<URL>] [<スクショの出力フォルダ>]
//   URL を省くと docs/ をこの場の http サーバで出す（file:// だと fetch の CORS が変わるため）。
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
let pw;
try { pw = require('playwright'); } catch { pw = require(path.join(process.env.APPDATA || '', 'npm/node_modules/playwright')); }

const here = path.dirname(fileURLToPath(import.meta.url));
const docs = path.resolve(here, '../../docs');
let url = process.argv[2];
const shots = process.argv[3];
let server;
if (!url) {
  server = http.createServer((req, res) => {
    const p = path.join(docs, decodeURIComponent(req.url.split('?')[0]).replace(/\/$/, '/index.html'));
    if (!p.startsWith(docs) || !fs.existsSync(p)) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { 'content-type': p.endsWith('.html') ? 'text/html; charset=utf-8' : 'application/octet-stream' });
    fs.createReadStream(p).pipe(res);
  });
  await new Promise((r) => server.listen(8080, '127.0.0.1', r));
  url = 'http://localhost:8080/';
}

const browser = await pw.chromium.launch({ headless: true });
let fail = 0;
const ok = (c, m) => { console.log(`${c ? 'PASS' : 'FAIL'} ${m}`); if (!c) fail++; };
for (const [w, h] of [[1280, 900], [390, 844]]) {
  const page = await browser.newPage({ viewport: { width: w, height: h } });
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(url, { waitUntil: 'load', timeout: 60000 });
  // 12 個の tx の再確認と遺言の照会が終わるまで待つ（「…」が消えるまで、最大 90 秒）
  await page.waitForFunction(() => !/(^|\s)…(\s|$)/m.test(document.body.innerText), null, { timeout: 90000 }).catch(() => {});
  const text = await page.innerText('body');
  if (w === 1280) {
    console.log('----- body (先頭 4000 字) -----\n' + text.slice(0, 4000) + '\n-----');
    ok(!/(Lasna|Sepolia) unreachable/.test(text), 'どの RPC も unreachable でない');
    ok(!/(^|\s)…(\s|$)/m.test(text), '読み込み中の「…」が残っていない（アドレスの省略は除く）');
    ok(/TRACKING\s*0 \(CRON off/i.test(text), 'Wills it is tracking が 0 (CRON off)');
    ok(/Reactive watches this vault\s*yes/i.test(text), 'Reactive watches this vault が yes');
    ok(/Released/.test(text), 'Stage on the vault が Released');
    ok(/Not tracked/.test(text), 'Stage on Lasna が Not tracked');
    const succ = (text.match(/✓ success/g) || []).length;
    ok(succ === 12, `記録した一巡の tx が 12 個とも ✓ success（${succ} 個）`);
    ok(errs.length === 0, `ページの JS のエラーなし（${errs.join(' / ').slice(0, 300)}）`);
  }
  if (shots) await page.screenshot({ path: path.join(shots, `live-page-${w}.png`), fullPage: true });
  await page.close();
}
await browser.close();
if (server) server.close();
console.log(fail ? `${fail} 件 FAIL` : '全部 PASS');
process.exit(fail ? 1 : 0);
