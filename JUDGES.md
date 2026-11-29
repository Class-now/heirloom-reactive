# Heirloom: check it in 2 minutes

**What it does:** lock ETH for an heir and pick an inactivity window. If you go silent for that long, Reactive Network releases the ETH to your heir. Any token you send, from any contract on the chain, counts as a sign of life, so you never have to remember to ping. No keeper, no bot, no server, and the heir doesn't have to do anything.

You don't need a wallet, a key or an `.env` for anything below.

## 1. Look (30 seconds)

| Open this | You see |
|---|---|
| The [live page](https://class-now.github.io/heirloom-reactive/) | The same contracts read live from your browser: what HeirloomReactive is tracking right now, any owner's will with its countdown, every tx of the recorded loop re-checked, and a form to create a will from your own wallet and watch it play out |
| The [live run table](README.md#live-run-nov-28-2026-240-second-window) in the README | One full live loop on Sepolia and Lasna: `createWill` → warning at 80% of the window → the owner sends a token somewhere else → Reactive revives the will → silence again → second warning → release of 0.001 ETH to the heir → tracking and CRON dropped. Each row links the trigger tx, the Lasna react tx and the Sepolia callback tx |
| [HeirloomReactive on Reactscan](https://lasna.reactscan.net/address/0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF) | Its react txs and the callback requests they emitted |
| [deployments/lasna.json](deployments/lasna.json), [evidence/](evidence/) | The addresses on both chains and the same loop as JSON |

## 2. Run (90 seconds)

```bash
./tools/check-live.sh
```

24 PASS / 0 FAIL on Nov 28, 2026. It reads Sepolia, Lasna and Sourcify live: code at each address, the vault ↔ reactive wiring, a forged callback sender rejected by the live vault, each step of the recorded loop in order, each callback delivered through Sepolia's callback proxy, the heir named in `Released`, the will marked Released, and each Lasna react tx. Needs Foundry's `cast`, `jq` and `curl`.

```bash
npm install
git clone --depth 1 https://github.com/Reactive-Network/reactive-lib-omni lib/reactive-lib-omni
npm test
```

12 end-to-end tests on an in-process EVM. A stand-in system contract sits at `0x8888…8888` and a relay plays Reactive's part: it feeds origin logs to `react()` through the system contract, forwards only logs matching subscriptions the contract holds, injects CRON ticks only while it is subscribed to CRON, and delivers callbacks from a proxy account with the reactive contract's address in the first argument.

## 3. Read (2 files, about 440 lines in all)

| File | What to look at |
|---|---|
| [src/HeirloomReactive.sol](src/HeirloomReactive.sol) (Lasna) | `react()` at [:93](src/HeirloomReactive.sol#L93-L122): tracks wills from the vault's events and counts the owner's outgoing transfers as life. `_track()` at [:130](src/HeirloomReactive.sol#L130-L146): the per-owner subscription on *every* contract, and CRON switched on with the first will. `_tick()` at [:170](src/HeirloomReactive.sol#L170-L198): the CRON scan that warns at 80% and releases at 100% |
| [src/HeirloomVault.sol](src/HeirloomVault.sol) (Sepolia) | `release()` at [:151](src/HeirloomVault.sol#L151-L166): only the callback proxy carrying our HeirloomReactive's address, and it re-checks the deadline on-chain. `HeirloomEscrow` at [:16](src/HeirloomVault.sol#L16-L31): heirs' ETH kept apart from the fee balance |

## Questions you might ask

**Couldn't anyone keep my will alive forever by sending me tokens?**
No. The subscription filters on `from = owner` ([`HeirloomReactive.sol:137`](src/HeirloomReactive.sol#L137)), so only transfers the owner *sends* count. Tokens sent *to* the owner are ignored (test 5).

**Can a forged or early callback pay the heir?**
No. `release()` accepts only Sepolia's callback proxy carrying the address of our HeirloomReactive, and it re-checks `lastSeen + window <= now` on-chain. A callback that arrives early just emits `ReleaseSkipped` (test 6). Forged `recordActivity` and `warn` calls are rejected, and a future timestamp is capped at the block time (test 12). `check-live.sh` sends a forged sender to the live vault and checks that it is rejected.

**What if there are thousands of wills?**
Each CRON tick checks 20 wills with a rotating cursor, so every will is reached within `ceil(n / 20)` ticks. Test 11 runs 25 wills: two ticks warn all 25, two more release all 25.

**Who pays Reactive's fees, and can they eat the inheritance?**
The vault's own balance pays callback fees. The heirs' ETH sits in a separate `HeirloomEscrow` that only the vault can move, and only to the heir or back to the owner (test 8). On Lasna, CRON is only subscribed while there is a will, so an idle contract is not billed.

**What does Heirloom still trust?**
Reactive Network and Sepolia's callback proxy, and the one HeirloomReactive the vault was built with. The deployer key can only call `setVault()`, once. See [Trust model](README.md#trust-model--limitations).
