// End-to-end test of the Heirloom loop on an in-process EVM (ganache), with a small relay that
// plays Reactive Network's part (omni model): a stand-in system contract sits at 0x8888…8888 and
// records subscriptions and callback requests; the relay turns origin-chain logs into LogRecords
// for react() (sent through the system contract, so msg.sender is SYSTEM), honours the
// subscriptions, injects CRON ticks only while the CRON subscription is held, and delivers each
// callback request through a "callback proxy" account with the reactive contract's address
// written into the first argument.
// Usage: node test/js/compile.mjs && node test/js/loop.test.mjs
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import ganache from 'ganache';
import { ethers } from 'ethers';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const art = (n) => JSON.parse(fs.readFileSync(path.join(root, 'out-js', `${n}.json`), 'utf8'));
const CRON100 = '0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70';
const CRON_SOURCE = '0x0000000000000000000000000000000000fffFfF';
const SYSTEM = '0x8888888888888888888888888888888888888888';
const ETH = ethers.parseEther;

const g = ganache.provider({ logging: { quiet: true }, chain: { chainId: 1337, hardfork: 'shanghai' },
  wallet: { totalAccounts: 6, defaultBalance: 1000 } });
const provider = new ethers.BrowserProvider(g);
const [deployer, proxy, owner, heir, stranger, owner2] = await Promise.all([0, 1, 2, 3, 4, 5].map((i) => provider.getSigner(i)));
const chainId = 1337n;

async function deploy(name, signer, ...args) {
  const a = art(name);
  const f = new ethers.ContractFactory(a.abi, a.bytecode, signer);
  const c = await f.deploy(...args);
  await c.waitForDeployment();
  return c;
}
const mine = (s) => g.request({ method: 'evm_increaseTime', params: [s] }).then(() => g.request({ method: 'evm_mine', params: [] }));

// The stand-in system contract lives at Reactive's SYSTEM address.
await g.request({ method: 'evm_setAccountCode', params: [SYSTEM, art('MockSystem').deployed] });
const system = new ethers.Contract(SYSTEM, art('MockSystem').abi, stranger);
const sysIface = system.interface;

// Reactive's documented order: reactive contract, then the callback contract with its address, then the setter.
const reactive = await deploy('HeirloomReactive', deployer, chainId, CRON100, { value: ETH('1') });
const reactiveAddr = (await reactive.getAddress()).toLowerCase();
const vault = await deploy('HeirloomVault', deployer, await proxy.getAddress(), reactiveAddr, 60, { value: ETH('1') });
const vaultAddr = (await vault.getAddress()).toLowerCase();
const token = await deploy('MockToken', deployer);

// ---------------------------------------------------------------- relay (stands in for Reactive)
const subs = new Set();          // "contract|topic0|topic1" held by the reactive contract
const key = (a, t0, t1) => `${a.toLowerCase()}|${BigInt(t0)}|${BigInt(t1)}`;
const IGNORE = BigInt('0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad');
const TRANSFER = ethers.id('Transfer(address,address,uint256)');
const watches = (who) => subs.has(key(ethers.ZeroAddress, TRANSFER, BigInt(who)));
const clockOn = () => subs.has(key(CRON_SOURCE, CRON100, IGNORE));
const blockNumber = async () => Number(await g.request({ method: 'eth_blockNumber', params: [] }));
const trace = [];                // what happened, for the assertions

// Applies the system-contract events in a receipt: subscription changes and callback requests.
async function applySystem(rx) {
  for (const l of rx.logs) {
    if (l.address.toLowerCase() !== SYSTEM.toLowerCase()) continue;
    const ev = sysIface.parseLog(l);
    if (!ev) continue;
    if (ev.name === 'Subscribed' || ev.name === 'Unsubscribed') {
      assert.equal(ev.args.rc.toLowerCase(), reactiveAddr);
      const k = key(ev.args.contract_, ev.args.topic0, ev.args.topic1);
      if (ev.name === 'Subscribed') subs.add(k); else subs.delete(k);
      const t0 = BigInt(ev.args.topic0);
      if (t0 === BigInt(TRANSFER)) trace.push(ev.name === 'Subscribed' ? 'watch' : 'unwatch');
      else if (t0 === BigInt(CRON100)) trace.push(ev.name === 'Subscribed' ? 'clock-on' : 'clock-off');
    } else if (ev.name === 'CallbackRequest') {
      assert.equal(ev.args.recipient.toLowerCase(), vaultAddr);
      assert.equal(ev.args.chainId, chainId);
      // Reactive overwrites the first argument with the requesting reactive contract's address.
      const payload = ev.args.payload.slice(0, 10) + ethers.zeroPadValue(ev.args.sender, 32).slice(2) + ev.args.payload.slice(74);
      const name = vault.interface.getFunction(payload.slice(0, 10)).name;
      trace.push(name);
      try { await proxy.call({ to: vaultAddr, data: payload }); } catch (e) { console.error('callback', name, 'reverts:', e.shortMessage, e.revert ?? e.data, payload); throw e; }
      await (await proxy.sendTransaction({ to: vaultAddr, data: payload, gasLimit: 500000 })).wait();
    }
  }
}

await applySystem(await (await reactive.setVault(vaultAddr)).wait());
let lastBlock = await blockNumber();

function toRecord(log, isCron = false) {
  const t = log.topics.map((x) => BigInt(x));
  return { chainId: isCron ? 0n : chainId, contractAddress: isCron ? CRON_SOURCE : log.address, topic0: t[0] ?? 0n, topic1: t[1] ?? 0n,
    topic2: t[2] ?? 0n, topic3: t[3] ?? 0n, data: log.data, blockNumber: BigInt(log.blockNumber ?? 0),
    opCode: BigInt(log.topics.length), blockHash: 0n, txHash: 0n, logIndex: 0n };
}

async function react(rec) {
  try { await system.deliver.staticCall(reactiveAddr, rec); } catch (e) { console.error('react reverts:', e.shortMessage, e.revert ?? e.data); }
  const rx = await (await system.deliver(reactiveAddr, rec, { gasLimit: 3_000_000 })).wait();
  await applySystem(rx);
}

async function relay() {
  // Deliver every new origin log the reactive contract is subscribed to, in order.
  for (;;) {
    const head = await blockNumber();
    if (head <= lastBlock) return;
    const logs = (await g.request({ method: 'eth_getLogs', params: [{ fromBlock: ethers.toQuantity(lastBlock + 1), toBlock: ethers.toQuantity(head) }] }))
      .map((l) => ({ ...l, blockNumber: Number(l.blockNumber) }));
    lastBlock = head;
    for (const log of logs) {
      const a = log.address.toLowerCase();
      if (a === vaultAddr && subs.has(key(vaultAddr, log.topics[0], IGNORE))) await react(toRecord(log));
      else if (log.topics[0] === TRANSFER && log.topics[1] && watches(log.topics[1])) await react(toRecord(log));
    }
  }
}
// A CRON tick reaches the contract only while it holds the CRON subscription.
async function cron() { if (!clockOn()) return; await react(toRecord({ address: CRON_SOURCE, topics: [CRON100], data: '0x' }, true)); await relay(); }
const bal = async (a) => BigInt(await g.request({ method: 'eth_getBalance', params: [typeof a === 'string' ? a : await a.getAddress(), 'latest'] }));
// Raw eth_getLogs: ethers caches the latest block number for a moment, which hides fresh logs.
const vaultEvents = async (name) => (await g.request({ method: 'eth_getLogs',
  params: [{ address: vaultAddr, fromBlock: '0x0', toBlock: 'latest', topics: [vault.interface.getEvent(name).topicHash] }] })).length;

// ---------------------------------------------------------------- scenarios
let n = 0;
const ok = (m) => console.log(`ok ${++n} - ${m}`);

// 1. Creating a will makes the reactive contract track it and subscribe to the owner's transfers.
await (await vault.connect(owner).createWill(await heir.getAddress(), 600, { value: ETH('5') })).wait();
await relay();
assert.equal(await reactive.ownersCount(), 1n);
assert.ok(watches(await owner.getAddress()));
assert.ok(clockOn());
assert.equal(await bal(await vault.escrow()), ETH('5'));
ok('createWill is tracked; the owner\'s Transfer subscription and the CRON clock are added');

// 2. Quiet but under 80% of the window: CRON does nothing.
await mine(300); await cron();
assert.equal(await vaultEvents('InactivityWarning'), 0);
ok('no warning before 80% of the window');

// 3. Past 80%: the vault gets a warning.
await mine(200); await cron();
assert.equal(await vaultEvents('InactivityWarning'), 1);
assert.equal((await vault.wills(await owner.getAddress())).stage, 2n);
ok('warning sent at 80% of the window');

// 4. The owner moves a token somewhere else on the chain: Reactive sees it and revives the will.
await (await token.mint(await owner.getAddress(), ETH('10'))).wait();
await (await token.connect(owner).transfer(await stranger.getAddress(), ETH('1'))).wait();
await relay();
assert.equal(await vaultEvents('Revived'), 1);
assert.equal((await vault.wills(await owner.getAddress())).stage, 1n);
ok('a token transfer from the owner, outside the vault, revives the will');

// 5. A token transfer TO the owner is not a sign of life (anyone can send tokens to anyone).
const before = (await vault.wills(await owner.getAddress())).lastSeen;
await mine(100);
await (await token.mint(await owner.getAddress(), 1n)).wait();
await (await token.connect(stranger).transfer(await owner.getAddress(), 1n)).wait();
await relay();
assert.equal((await vault.wills(await owner.getAddress())).lastSeen, before);
ok('incoming transfers do not count as activity');

// 6. Early or forged release attempts fail or are skipped.
await assert.rejects(vault.connect(stranger).release(ethers.ZeroAddress, await owner.getAddress()));
await assert.rejects(vault.connect(proxy).release(await stranger.getAddress(), await owner.getAddress()));
await assert.rejects(reactive.connect(stranger).react(toRecord({ address: CRON_SOURCE, topics: [CRON100], data: '0x' }, true)));
await assert.rejects(reactive.connect(stranger).setVault(await stranger.getAddress()));
await assert.rejects(reactive.setVault(await stranger.getAddress()));
await (await vault.connect(proxy).release(reactiveAddr, await owner.getAddress())).wait();
assert.equal(await vaultEvents('ReleaseSkipped'), 1);
assert.equal(await vaultEvents('Released'), 0);
ok('release needs the proxy, our reactive contract, and an expired window; react() and setVault() reject outsiders');

// 7. Silence for the full window: warning, then release to the heir; tracking and subscription dropped.
const heirBefore = await bal(await heir.getAddress());
await mine(500); await cron();
assert.equal(await vaultEvents('InactivityWarning'), 2);
await mine(150); await cron();
assert.equal(await vaultEvents('Released'), 1);
assert.equal(await bal(await heir.getAddress()) - heirBefore, ETH('5'));
assert.equal(await reactive.ownersCount(), 0n);
assert.ok(!watches(await owner.getAddress()));
assert.ok(!clockOn());
ok('after the full window the heir receives exactly the 5 ETH; tracking, subscription and the CRON clock are dropped');

// 8. Callback fees come out of the vault's own balance, never the escrow.
assert.equal(await bal(await vault.getAddress()), ETH('1'));
assert.equal(await bal(await vault.escrow()), 0n);
ok('inheritances sit in a separate escrow, apart from the fee balance');

// 9. ping() keeps a second will alive; cancel() refunds and stops tracking.
await (await vault.connect(owner2).createWill(await heir.getAddress(), 600, { value: ETH('2') })).wait();
await relay();
await mine(500); await cron();
await (await vault.connect(owner2).ping()).wait(); await relay();
assert.equal((await vault.wills(await owner2.getAddress())).stage, 1n);
await mine(500); await cron();
assert.equal(await vaultEvents('Released'), 1);
await (await vault.connect(owner2).cancel()).wait(); await relay();
assert.equal(await reactive.ownersCount(), 0n);
assert.ok(!clockOn());
ok('ping() revives a warned will; cancel() refunds, stops tracking and stops the clock');

// 10. Many wills: the rotating cursor reaches all of them.
const signers = await Promise.all([6, 7, 8].map(() => ethers.Wallet.createRandom().connect(provider)));
for (const w of signers) {
  await (await owner.sendTransaction({ to: w.address, value: ETH('2') })).wait();
  await (await vault.connect(w).createWill(await heir.getAddress(), 120, { value: ETH('0.1') })).wait();
}
await relay();
await mine(100); await cron();
await mine(60); await cron();
assert.equal(await vaultEvents('Released'), 4);
ok('every tracked will is scanned and released');

// 11. More wills than one CRON tick checks (SCAN_PER_TICK = 20): the rotating cursor still reaches all of them.
const many = Array.from({ length: 25 }, () => ethers.Wallet.createRandom().connect(provider));
for (const w of many) {
  await (await owner.sendTransaction({ to: w.address, value: ETH('1') })).wait();
  await (await vault.connect(w).createWill(await heir.getAddress(), 120, { value: ETH('0.01') })).wait();
}
await relay();
assert.equal(await reactive.ownersCount(), 25n);
const warnedBefore = await vaultEvents('InactivityWarning');
const releasedBefore = await vaultEvents('Released');
await mine(100); await cron(); await cron();
assert.equal(await vaultEvents('InactivityWarning') - warnedBefore, 25);
await mine(30); await cron(); await cron();
assert.equal(await vaultEvents('Released') - releasedBefore, 25);
assert.equal(await reactive.ownersCount(), 0n);
for (const w of many) assert.equal((await vault.wills(w.address)).stage, 3n);
ok('25 wills, more than one tick scans: two ticks warn all 25 and two more release all 25');

// 12. Nobody but our reactive contract can keep a will alive or warn it, and even ours cannot push the deadline past now + window.
await (await vault.connect(owner).createWill(await heir.getAddress(), 600, { value: ETH('1') })).wait();
await relay();
const far = BigInt((await provider.getBlock('latest')).timestamp) + 10n ** 9n;
await assert.rejects(vault.connect(stranger).recordActivity(await stranger.getAddress(), await owner.getAddress(), far));
await assert.rejects(vault.connect(proxy).recordActivity(await stranger.getAddress(), await owner.getAddress(), far));
await assert.rejects(vault.connect(stranger).warn(reactiveAddr, await owner.getAddress()));
await assert.rejects(vault.connect(stranger).ping());
await (await vault.connect(proxy).recordActivity(reactiveAddr, await owner.getAddress(), far)).wait();
const now12 = BigInt((await provider.getBlock('latest')).timestamp);
assert.ok((await vault.releaseAt(await owner.getAddress())) <= now12 + 600n);
ok('forged revive and warn callbacks are rejected; a future timestamp is capped at the block time');

console.log('trace:', trace.join(' '));
console.log(`all ${n} passed`);
process.exit(0);
