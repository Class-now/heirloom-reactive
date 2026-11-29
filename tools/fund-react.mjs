// HeirloomReactive の lREACT を足す（審査員が「Try it」で遺言を作れるように）。鍵は環境変数で渡し、表示しない。
//   faucet: FROM_KEY の Sepolia の SepETH から手数料分を残して Reactive の faucet（1 SepETH → 100 lREACT）に request(TO) で送る
//     node tools/fund-react.mjs faucet <TO> [<送る SepETH、省くと残高から手数料分を引いた全部>]
//   topup:  FROM_KEY の Lasna の lREACT を HeirloomReactive に送る（Lasna は最悪の手数料を値の上に取り置くので余らせる）
//     node tools/fund-react.mjs topup [<送る lREACT、省くと残高から 0.01 を引いた全部>]
//   bal:    関係するアドレスの残高だけ出す
// ethers は ETHERS_DIR（既定 %LOCALAPPDATA%/heirloom-tools）の node_modules から読む。
import { createRequire } from 'node:module';
import path from 'node:path';

const dir = process.env.ETHERS_DIR || path.join(process.env.LOCALAPPDATA || '', 'heirloom-tools');
const { ethers } = createRequire(path.join(dir, 'package.json'))('ethers');

const SEP = new ethers.JsonRpcProvider(process.env.SEPOLIA_RPC || 'https://ethereum-sepolia-rpc.publicnode.com');
const LAS = new ethers.JsonRpcProvider(process.env.LASNA_RPC || 'https://lasna-rpc.rnk.dev/');
const FAUCET = '0x9b9BB25f1A81078C544C829c5EB7822d747Cf434';
const REACTIVE = '0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF';
const VAULT = '0x5244b6F267B657FE25A8352d2E1b3Aa3ba721b47';
const DEPLOYER = '0xee1F62eD8DdD1E22DFe647CFbA93BdD3C820ea10';
const OWNER = '0x70D9F19484C9d1b15cBC9e941945Ae0bb7071D98';
const f = (w) => ethers.formatEther(w);

const [mode, a1, a2] = process.argv.slice(2);
if (mode === 'bal') {
  for (const [n, p, a] of [['reactive (Lasna)', LAS, REACTIVE], ['vault (Sepolia)', SEP, VAULT], ['deployer Sepolia', SEP, DEPLOYER], ['deployer Lasna', LAS, DEPLOYER], ['owner Sepolia', SEP, OWNER], ['owner Lasna', LAS, OWNER]]) console.log(n.padEnd(18), f(await p.getBalance(a)));
  process.exit(0);
}
const key = process.env.FROM_KEY;
if (!key) { console.error('FROM_KEY が無い'); process.exit(2); }
if (mode === 'faucet') {
  const w = new ethers.Wallet(key, SEP);
  const to = ethers.getAddress(a1);
  const data = new ethers.Interface(['function request(address)']).encodeFunctionData('request', [to]);
  const bal = await SEP.getBalance(w.address);
  const fee = await SEP.getFeeData();
  const gas = await SEP.estimateGas({ from: w.address, to: FAUCET, data, value: 1n });
  const reserve = (gas * 3n / 2n) * (fee.maxFeePerGas ?? fee.gasPrice) * 2n;
  const value = a2 ? ethers.parseEther(a2) : bal - reserve;
  console.log(`from ${w.address} 残高 ${f(bal)} → faucet に ${f(value)} SepETH（request(${to})、手数料の取り置き ${f(reserve)}）`);
  if (value <= 0n) { console.error('送れる額が無い'); process.exit(1); }
  const tx = await w.sendTransaction({ to: FAUCET, data, value, gasLimit: gas * 3n / 2n });
  const r = await tx.wait();
  console.log('tx', tx.hash, 'status', r.status);
} else if (mode === 'topup') {
  const w = new ethers.Wallet(key, LAS);
  const bal = await LAS.getBalance(w.address);
  const fee = await LAS.getFeeData();
  const gasLimit = 100000n;
  // Lasna は EIP-1559 の tip 0 を弾く（11-29「gas tip cap 0, minimum needed 1」）ので legacy の gasPrice で送る
  const gasPrice = fee.gasPrice;
  const reserve = gasLimit * gasPrice;
  const value = a1 ? ethers.parseEther(a1) : bal - reserve - ethers.parseEther('0.01');
  console.log(`from ${w.address} 残高 ${f(bal)} → HeirloomReactive に ${f(value)} lREACT（取り置き ${f(reserve)}）`);
  if (value <= 0n) { console.error('送れる額が無い'); process.exit(1); }
  const tx = await w.sendTransaction({ to: REACTIVE, value, gasLimit, type: 0, gasPrice });
  const r = await tx.wait();
  console.log('tx', tx.hash, 'status', r.status, '→ reactive', f(await LAS.getBalance(REACTIVE)));
} else { console.error('mode は faucet・topup・bal'); process.exit(2); }
