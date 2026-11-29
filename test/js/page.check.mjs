// Offline check of docs/index.html: serves the page, answers its JSON-RPC calls with ABI-encoded
// fixtures (a Warned will 85% through its window, a Lasna tracker in Warned, the recorded run's receipts),
// and checks what the page shows. Run: node test/js/page.check.mjs [screenshot.png]
// Needs Playwright (require('playwright')) and the devDependency ethers.
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { AbiCoder } from 'ethers';
const require = createRequire(import.meta.url);
const { chromium } = require('playwright');

const abi = AbiCoder.defaultAbiCoder();
const html = readFileSync(new URL('../../docs/index.html', import.meta.url), 'utf8');
const VAULT = '0x5244b6f267b657fe25a8352d2e1b3aa3ba721b47';
const HEIR = '0xEB35C9C732955aA12158325Cbf327656da07D597';
const NOW = 1795996800, WIN = 600, SEEN = NOW - 510; // 85% through the window
const hex = (n) => '0x' + BigInt(n).toString(16);
const seenMethods = new Set();
const CORS = { 'access-control-allow-origin': '*', 'access-control-allow-headers': 'content-type', 'access-control-allow-methods': 'POST, OPTIONS' };

function answer(chain, { method, params }) {
  seenMethods.add(chain + ':' + method);
  switch (method) {
    case 'eth_blockNumber': return hex(chain === 'lasna' ? 1234567 : 9876543);
    case 'eth_getBalance': return hex(chain === 'lasna' ? 130n * 10n ** 15n : 18n * 10n ** 15n);
    case 'eth_getBlockByNumber': return { timestamp: hex(NOW) };
    case 'eth_getTransactionReceipt':
      // one reverted tx to see the red path
      return { status: params[0].startsWith('0x63f1a0') ? '0x0' : '0x1', blockNumber: '0x10' };
    case 'eth_call': {
      const data = params[0].data, sel = data.slice(0, 10);
      if (sel === '0xb9488546') return abi.encode(['uint256'], [1]);
      if (sel === '0xfbfa77cf') return abi.encode(['address'], [VAULT]);
      if (sel === '0xac66a3ef') return abi.encode(['uint64'], [60]);
      if (sel === '0xa4cb92fa') return abi.encode(['address', 'uint64', 'uint64', 'uint8', 'uint256'], [HEIR, WIN, SEEN, 2, 10n ** 15n]);
      if (sel === '0x22d90ef9') return abi.encode(['uint64', 'uint64', 'uint64', 'uint64', 'uint8', 'uint32'], [WIN, SEEN, SEEN, 0, 2, 0]);
      throw new Error('unexpected selector ' + sel);
    }
  }
  throw new Error('unexpected method ' + method);
}

const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1100, height: 900 } });
const errors = [];
page.on('pageerror', (e) => errors.push(String(e)));
await page.route('https://heirloom.test/**', (r) => r.fulfill({ contentType: 'text/html', body: html }));
for (const [chain, url] of [['sepolia', 'https://ethereum-sepolia-rpc.publicnode.com/'], ['lasna', 'https://lasna-rpc.rnk.dev/']]) {
  await page.route((u) => u.href === url, (r) => {
    if (r.request().method() === 'OPTIONS') return r.fulfill({ status: 204, headers: CORS });
    const req = JSON.parse(r.request().postData());
    let body;
    try { body = { jsonrpc: '2.0', id: req.id, result: answer(chain, req) }; }
    catch (e) { errors.push(e.message); body = { jsonrpc: '2.0', id: req.id, error: { message: e.message } }; }
    return r.fulfill({ contentType: 'application/json', headers: CORS, body: JSON.stringify(body) });
  });
}
await page.goto('https://heirloom.test/');
try { await page.waitForFunction(() => document.querySelectorAll('#steps .ok, #steps .bad').length >= 12, null, { timeout: 15000 }); } catch (e) { console.log('TIMEOUT', errors, await page.textContent('#steps'), await page.textContent('#health')); process.exit(1); }
const t = async (id) => (await page.textContent('#' + id)).trim();
const checks = [
  ['h-owners', /^1 \(CRON on\)$/],
  ['h-rbal', /^0\.13 lREACT$/],
  ['h-vbal', /^0\.018 SepETH$/],
  ['h-min', /^60 s$/],
  ['h-link', /^yes/],
  ['h-blocks', /Sepolia 9,876,543 · Lasna 1,234,567/],
  ['w-stage', /^Warned$/],
  ['w-heir', /^0xeb35c9…07d597$/i],
  ['w-bal', /^0\.001 SepETH$/],
  ['w-window', /^10 min$/],
  ['w-release', /in 90 s/],
  ['t-stage', /^Warned$/],
];
let fail = 0;
for (const [id, re] of checks) {
  const v = await t(id);
  const ok = re.test(v);
  if (!ok) fail++;
  console.log((ok ? 'PASS' : 'FAIL') + '  #' + id + ' = ' + JSON.stringify(v));
}
const bar = await page.getAttribute('#w-bar', 'style');
const barOk = /width: 85(\.0)?%/.test(bar) && (await page.getAttribute('#w-bar', 'class')) === 'w';
console.log((barOk ? 'PASS' : 'FAIL') + '  progress bar ' + bar);
if (!barOk) fail++;
const reverted = await page.locator('#steps .bad').count();
console.log((reverted === 1 ? 'PASS' : 'FAIL') + '  reverted receipts shown: ' + reverted);
if (reverted !== 1) fail++;
const links = await page.locator('#steps a').count();
console.log((links === 12 ? 'PASS' : 'FAIL') + '  links in the run table: ' + links);
if (links !== 12) fail++;
// unreachable chain: Lasna refuses
await page.unrouteAll({ behavior: 'ignoreErrors' });
await page.route((u) => u.href === 'https://lasna-rpc.rnk.dev/', (r) => r.abort());
await page.route((u) => u.href === 'https://ethereum-sepolia-rpc.publicnode.com/', (r) => {
  if (r.request().method() === 'OPTIONS') return r.fulfill({ status: 204, headers: CORS });
  const req = JSON.parse(r.request().postData());
  return r.fulfill({ contentType: 'application/json', headers: CORS, body: JSON.stringify({ jsonrpc: '2.0', id: req.id, result: answer('sepolia', req) }) });
});
await page.click('#go');
await page.waitForFunction(() => document.querySelector('#t-stage').textContent.includes('unreachable'));
console.log('PASS  Lasna down -> ' + (await t('t-stage')) + ', vault still ' + (await t('w-stage')));
if (process.argv[2]) await page.screenshot({ path: process.argv[2], fullPage: true });
if (errors.length) { console.log('FAIL  page errors: ' + errors.join(' | ')); fail++; }
await browser.close();
console.log(fail ? fail + ' FAIL' : 'all PASS');
process.exit(fail ? 1 : 0);
