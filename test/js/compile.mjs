// Compiles src/*.sol with solc-js (no Foundry needed). Usage: node test/js/compile.mjs <reactive-lib/src dir>
// Writes out-js/<Contract>.json with abi and bytecode.
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const solc = require('solc');
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const libDir = path.resolve(process.argv[2] || path.join(root, 'lib/reactive-lib-omni/src'));

const sources = {};
for (const f of ['src/HeirloomVault.sol', 'src/HeirloomReactive.sol', 'src/mocks/MockToken.sol', 'test/js/MockSystem.sol']) {
  sources[f] = { content: fs.readFileSync(path.join(root, f), 'utf8') };
}
function findImports(p) {
  const real = p.startsWith('reactive-lib/') ? path.join(libDir, p.slice('reactive-lib/'.length)) : path.join(root, p);
  try { return { contents: fs.readFileSync(real, 'utf8') }; } catch { return { error: `not found ${p}` }; }
}
const input = {
  language: 'Solidity',
  sources,
  settings: { optimizer: { enabled: true, runs: 200 }, viaIR: true, evmVersion: 'shanghai',
    outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object'] } } },
};
const out = JSON.parse(solc.compile(JSON.stringify(input), { import: findImports }));
let bad = false;
for (const e of out.errors || []) { console.error(e.formattedMessage); if (e.severity === 'error') bad = true; }
if (bad) process.exit(1);
fs.mkdirSync(path.join(root, 'out-js'), { recursive: true });
for (const [file, cs] of Object.entries(out.contracts)) {
  for (const [name, c] of Object.entries(cs)) {
    fs.writeFileSync(path.join(root, 'out-js', `${name}.json`), JSON.stringify({ abi: c.abi, bytecode: '0x' + c.evm.bytecode.object, deployed: '0x' + c.evm.deployedBytecode.object }));
    console.log('compiled', file, name, c.evm.bytecode.object.length / 2, 'bytes');
  }
}
