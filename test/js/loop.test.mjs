// End-to-end test of the Heirloom loop on an in-process EVM (ganache), with a small relay that
// plays Reactive Network's part: it turns origin-chain logs into LogRecords for react(), honours
// the subscriptions the reactive contract asks for, injects CRON ticks, and delivers Callback
// events through a "callback proxy" account with the RVM id written into the first argument.
// Usage: node test/js/compile.mjs <reactive-lib/src> && node test/js/loop.test.mjs
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import ganache from 'ganache';
import { ethers } from 'ethers';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const art = (n) => JSON.parse(fs.readFileSync(path.join(root, 'out-js', `${n}.json`), 'utf8'));
const CRON100 = '0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70';
const SERVICE = '0x0000000000000000000000000000000000fffFfF';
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

const vault = await deploy('HeirloomVault', deployer, await proxy.getAddress(), 60, { value: ETH('1') });
const reactive = await deploy('HeirloomReactive', deployer, chainId, await vault.getAddress(), CRON100);
const token = await deploy('MockToken', deployer);
const vaultAddr = (await vault.getAddress()).toLowerCase();
const reactiveAddr = (await reactive.getAddress()).toLowerCase();
const rvmId = await deployer.getAddress();
if (process.env.DEBUG) console.log('addr vault', vaultAddr, 'reactive', reactiveAddr, 'token', (await token.getAddress()).toLowerCase(), 'proxy', (await proxy.getAddress()).toLowerCase(), 'stranger', (await stranger.getAddress()).toLowerCase(), 'deployer', rvmId.toLowerCase());

// ---------------------------------------------------------------- relay (stands in for Reactive)
const watched = new Set();       // owners with a Transfer subscription (asked for via watchOwner)
const blockNumber = async () => Number(await g.request({ method: 'eth_blockNumber', params: [] }));
let lastBlock = await blockNumber();
const trace = [];                // what happened, for the assertions
const cbIface = new ethers.Interface(['event Callback(uint256 indexed chain_id, address indexed _contract, uint64 indexed gas_limit, bytes payload)']);
const vaultIface = new ethers.Interface(art('HeirloomVault').abi);
const TRANSFER = ethers.id('Transfer(address,address,uint256)');

function toRecord(log, isCron = false) {
  const t = log.topics.map((x) => BigInt(x));
  return { chain_id: chainId, _contract: isCron ? SERVICE : log.address, topic_0: t[0] ?? 0n, topic_1: t[1] ?? 0n,
    topic_2: t[2] ?? 0n, topic_3: t[3] ?? 0n, data: log.data, block_number: BigInt(log.blockNumber ?? 0),
    op_code: 0n, block_hash: 0n, tx_hash: 0n, log_index: 0n };
}

async function react(rec) {
  try { await reactive.connect(stranger).react.staticCall(rec); } catch (e) { console.error('react reverts:', e.shortMessage, e.revert ?? e.data); }
  const rx = await (await reactive.connect(stranger).react(rec, { gasLimit: 3_000_000 })).wait();
  if (process.env.DEBUG) console.log('react', rec.topic_0.toString(16).slice(0, 8), 'status', rx.status, 'logs', rx.logs.length);
  for (const l of rx.logs) {
    if (l.address.toLowerCase() !== reactiveAddr) continue;
    let ev; try { ev = cbIface.parseLog(l); } catch { continue; }
    if (!ev) continue;
    const target = ev.args._contract.toLowerCase();
    // Reactive overwrites the first 160 bits argument with the RVM id.
    const payload = ev.args.payload.slice(0, 10) + ethers.zeroPadValue(rvmId, 32).slice(2) + ev.args.payload.slice(74);
    const fn = payload.slice(0, 10);
    if (target === reactiveAddr) {
      // Self-callback on Reactive Network: apply the subscription change.
      const [, who] = ethers.AbiCoder.defaultAbiCoder().decode(['address', 'address'], '0x' + payload.slice(10));
      const name = reactive.interface.getFunction(fn).name;
      if (name === 'watchOwner') watched.add(who.toLowerCase()); else watched.delete(who.toLowerCase());
      trace.push(name);
    } else if (target === vaultAddr) {
      const name = vault.interface.getFunction(fn).name;
      trace.push(name);
      try { await proxy.call({ to: vaultAddr, data: payload }); } catch (e) { console.error('callback', name, 'reverts:', e.shortMessage, e.revert ?? e.data, payload); throw e; }
      const tx = await proxy.sendTransaction({ to: vaultAddr, data: payload, gasLimit: 500000 });
      const r = await tx.wait().catch((e) => { console.error('callback tx failed', name, e.receipt?.gasUsed); throw e; });
      if (process.env.DEBUG) console.log('callback', name, 'gas', r.gasUsed);
    }
  }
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
      if (a === vaultAddr) await react(toRecord(log));
      else if (log.topics[0] === TRANSFER && log.topics[1] && watched.has(ethers.getAddress('0x' + log.topics[1].slice(26)).toLowerCase()))
        await react(toRecord(log));
    }
  }
}
async function cron() { if (process.env.DEBUG) console.log('cron at', (await provider.getBlock('latest')).timestamp); await react(toRecord({ address: SERVICE, topics: [CRON100], data: '0x' }, true)); await relay(); }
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
assert.ok(watched.has((await owner.getAddress()).toLowerCase()));
assert.equal(await bal(await vault.escrow()), ETH('5'));
ok('createWill is tracked and the owner\'s Transfer subscription is requested');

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
await (await vault.connect(proxy).release(rvmId, await owner.getAddress())).wait();
assert.equal(await vaultEvents('ReleaseSkipped'), 1);
assert.equal(await vaultEvents('Released'), 0);
ok('release needs the proxy, our RVM id, and an expired window (early callback is skipped)');

// 7. Silence for the full window: warning, then release to the heir; tracking and subscription dropped.
const heirBefore = await bal(await heir.getAddress());
await mine(500); await cron();
assert.equal(await vaultEvents('InactivityWarning'), 2);
await mine(150); await cron();
assert.equal(await vaultEvents('Released'), 1);
assert.equal(await bal(await heir.getAddress()) - heirBefore, ETH('5'));
assert.equal(await reactive.ownersCount(), 0n);
assert.ok(!watched.has((await owner.getAddress()).toLowerCase()));
ok('after the full window the heir receives exactly the 5 ETH; tracking and subscription are dropped');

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
ok('ping() revives a warned will; cancel() refunds and stops tracking');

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

console.log('trace:', trace.join(' '));
console.log(`all ${n} passed`);
process.exit(0);
