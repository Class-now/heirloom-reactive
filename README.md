# Heirloom: a dead man's switch that nobody has to run

**Track:** Set It and Forget It · **Chains:** Ethereum Sepolia (origin and destination) + Reactive Lasna · **Built at:** Reactive Omni Buildathon, Nov 5 – Dec 5, 2026

Lock ETH for an heir and pick a window, say 180 days. If you go silent for that long, the ETH goes to your heir. There's no keeper, no bot, no server, and the heir doesn't have to do anything. A Reactive contract keeps the clock.

## The problem

Self-custody has no plan for when the owner dies or loses their keys. Today's on-chain wills and dead man's switches all have the same weak point: something has to notice the deadline has passed and send the transaction.
- **The heir claims.** They need to know the contract exists, have gas, and understand what to do.
- **A keeper bot claims.** Someone has to keep running it for years, and you have to trust it.
- **The owner has to keep pinging.** Forget to ping while you're actually using your wallet, and your heir gets everything.

Heirloom deals with all three. The reactive contract decides when to warn and when to release. It also counts the owner's normal wallet use as proof of life: any token transfer the owner sends, from any contract on the chain, resets the clock. You never have to remember to ping.

## How it works

```mermaid
sequenceDiagram
    participant O as Owner (Sepolia)
    participant V as HeirloomVault (Sepolia)
    participant T as Any ERC-20 / ERC-721 (Sepolia)
    participant R as HeirloomReactive (Lasna)
    participant C as CRON (Lasna)
    O->>V: createWill(heir, window) + ETH
    V-->>R: WillCreated → track owner
    R->>R: subscribe Transfer(from = owner, any contract), start CRON
    O->>T: transfer(...) (normal wallet use)
    T-->>R: Transfer(owner → x) → lastSeen = now
    C-->>R: tick: silent for 80% of window?
    R->>V: callback warn(owner) → InactivityWarning
    O->>T: any transfer again
    T-->>R: Transfer → revive
    R->>V: callback recordActivity(owner, t) → Revived
    C-->>R: tick: silent for 100% of window?
    R->>V: callback release(owner)
    V->>V: re-checks lastSeen + window ≤ now on-chain
    V-->>O: Released: ETH sent to the heir
    V-->>R: Released → stop tracking, unsubscribe, stop CRON when idle
```

**`HeirloomReactive`** (Lasna) runs the logic. The other contracts just carry out what it decides.
- **Built for the omni model.** It uses [reactive-lib-omni](https://github.com/Reactive-Network/reactive-lib-omni): `react()` runs on Lasna itself, called by the system contract (`onlySystem`), so it changes its own subscriptions directly and asks for callbacks with `SYSTEM.requestCallbackV_1_0()`.
- **Subscriptions.** `setVault()` (deployer only, once) subscribes to the vault's `WillCreated`, `WillUpdated`, `Heartbeat`, `WillCancelled` and `Released` events.
- **Per-owner watch.** When a will is created, `react()` subscribes to `Transfer(from = owner)` on *any* contract (`address(0)`). It drops that subscription when the will ends.
- **CRON only when needed.** CRON ticks are billed whether or not there is work, so the contract subscribes to the CRON topic when the first will appears and unsubscribes when the last one ends. An idle Heirloom costs nothing.
- **Clock.** It keeps each owner's `lastSeen`. Only transfers *sent* by the owner count; tokens anyone sends *to* the owner don't.
- **CRON scan.** On each tick it checks wills with a rotating cursor, 20 per tick, so any number of wills is covered. It warns at 80% of the window and releases at 100%. If a release doesn't go through, it retries every quarter window.
- **Syncing the vault.** It tells the vault about outside activity right away when a will has been warned. Otherwise it does so at most once per quarter window, which keeps callback fees bounded.

**`HeirloomVault`** (Sepolia) holds the wills and receives the callbacks.
- **Who can call back.** A callback must come through the callback proxy (`onlyServiceProvider`) and carry the address of our HeirloomReactive, which Reactive writes into the first argument (`onlyCallbackSender`). The vault is deployed after the reactive contract so that address is fixed at construction.
- **On-chain re-check.** `release()` checks the deadline again on-chain. A wrong, replayed or early callback can't pay out; the vault just emits `ReleaseSkipped`.
- **Owner actions.** The owner can `ping()`, `deposit()`, `updateWill()` or `cancel()` at any time. Each of these counts as proof of life.

**`HeirloomEscrow`** holds the heirs' ETH, separate from the vault's own balance. The vault's balance pays Reactive's callback fees through `pay()`, so a fee can never come out of an inheritance. Both contracts expose `coverDebt()` so anyone can settle a debt from their balance and restart them.

## Judging criteria

| Criterion | Where to look |
|---|---|
| **Execution** | `deployments/lasna.json` (addresses), `evidence/` (origin tx → Lasna react tx → Sepolia callback tx for warn, revive and release), and the demo video. |
| **Integration** | The reactive contract does the real work: it holds all the per-owner state and the time logic, and it adds and drops its own subscriptions. Remove it and the vault can't release at all. Following an owner's transfers across *every* contract is something only Reactive's event subscriptions can do. |
| **Usefulness** | Inheritance in self-custody is a real, unsolved gap. You set it up once and never think about it again, because normal wallet use keeps it alive. |
| **Craft** | Ten end-to-end tests run the whole loop on an in-process EVM, with a relay standing in for Reactive. They cover warning, revive by an outside transfer, incoming transfers ignored, forged and early callbacks rejected, release of the exact amount, fee/escrow separation, `ping()`/`cancel()`, and many wills. |

### Live run (Nov 28, 2026, 240-second window)

Contracts (all verified on [Sourcify](https://sourcify.dev), exact match):

| Contract | Chain | Address |
|---|---|---|
| HeirloomReactive | Reactive Lasna | [`0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF`](https://lasna.reactscan.net/address/0x7Aea6C995BA3D371438A6927CA89d596DA2C6BdF) |
| HeirloomVault | Ethereum Sepolia | [`0x5244b6F267B657FE25A8352d2E1b3Aa3ba721b47`](https://sepolia.etherscan.io/address/0x5244b6F267B657FE25A8352d2E1b3Aa3ba721b47) |
| HeirloomEscrow | Ethereum Sepolia | [`0x5c1646917fAE9FdB21cca71CB78A1E3640C228AF`](https://sepolia.etherscan.io/address/0x5c1646917fAE9FdB21cca71CB78A1E3640C228AF) |
| MockToken (HDT) | Ethereum Sepolia | [`0xd3a2A220b17977F034ABe37a28D8202d48f4e9c3`](https://sepolia.etherscan.io/address/0xd3a2A220b17977F034ABe37a28D8202d48f4e9c3) |

The full loop, in order (`evidence/run-20261128T102528Z.json`):

| Step | Trigger tx | Reactive tx (Lasna) | Callback tx (Sepolia) |
|---|---|---|---|
| Will created, owner tracked, CRON on | [createWill](https://sepolia.etherscan.io/tx/0x84c009fc3baf9f4975c55633c7f943733968c10bc4c4bcedbdc37a11b9779499) | [react](https://lasna.reactscan.net/tx/0xfb2cc4611910c3a48f8f21595886bdc9c80cb955b8bc89a8c2fc823458ef1d05) | none needed |
| 80% silent → warning | Cron100 tick | [react](https://lasna.reactscan.net/tx/0x53e31fcc858205b0ba592003f27c2b60538636a9b27c04210f8ebd992e1575a2) | [warn → InactivityWarning](https://sepolia.etherscan.io/tx/0xb9df929bd3dbd0bb2e0058894c84d80e279016a0eb0ae1994af884b4e6110096) |
| Owner moves a token elsewhere → revived | [HDT transfer](https://sepolia.etherscan.io/tx/0x61a8d7fcbbf9b44f61a10d412b219e0dfef5f68ad7277a116d17e3581f12c8fc) | [react](https://lasna.reactscan.net/tx/0x738937e2622b5986e17dc8606b1c67092e919a67c8777dd2f14e541c9abfae5d) | [recordActivity → Revived](https://sepolia.etherscan.io/tx/0x731520a92c33682cf773ff35f4f8c1c13e5c2354eb0f10f1962a76546048f32c) |
| 80% silent again → warning | Cron100 tick | [react](https://lasna.reactscan.net/tx/0x63f1a031c03ca1e9e92e1c4be0949645654883d85072703fb9f7d2aa0d46f550) | [warn → InactivityWarning](https://sepolia.etherscan.io/tx/0x720d0aebc5a6267f55688ad19e2ed6a23f7982322da572a0c7ce63aa34c0e87a) |
| 100% silent → release, 0.001 ETH to the heir | Cron100 tick | [react](https://lasna.reactscan.net/tx/0x786cb4f7f97c8e46869458d3f0b8206c9b609da0170d4d37a2dd34f1a98b2831) | [release → Released](https://sepolia.etherscan.io/tx/0x7b3f55ddc3a6c88dd877100fb9a213c0e846d21e48a1c34be89aae52711f58a9) |
| Released → tracking dropped, CRON off | Released event | [react](https://lasna.reactscan.net/tx/0x13be0fdc87677c30f4acc8466e7273da491c377424a1048980234b541d46aa27) | none needed |

After the last step the contract holds no wills, so it has unsubscribed from CRON and no more reactive transactions are billed.

## Run the tests

```bash
npm install
git clone --depth 1 https://github.com/Reactive-Network/reactive-lib-omni lib/reactive-lib-omni
npm test            # compiles with solc-js and runs test/js/loop.test.mjs
```

The tests run without Foundry or a network. `test/js/loop.test.mjs` places a stand-in system contract (`test/js/MockSystem.sol`) at Reactive's address `0x8888…8888`, deploys the contracts in Reactive's documented order, and runs a small relay in Reactive Network's place:
- It feeds origin logs to `react()` through the system contract, so `onlySystem` is exercised.
- It only forwards logs matching subscriptions the contract actually holds, including the per-owner `Transfer` ones.
- It injects CRON ticks only while the contract holds the CRON subscription.
- It delivers each callback request from a proxy account, with the reactive contract's address written into the first argument, the way Reactive does.

## Deploy and run the live demo

```bash
git clone --depth 1 https://github.com/Reactive-Network/reactive-lib-omni lib/reactive-lib-omni   # if not done above
export SEPOLIA_RPC=... LASNA_RPC=https://lasna-rpc.rnk.dev/ PRIVATE_KEY=0x... SEPOLIA_CALLBACK_PROXY=0x...
./script/deploy.sh   # HeirloomReactive on Lasna, then the vault on Sepolia, then setVault; writes deployments/lasna.json
export OWNER_KEY=0x... HEIR=0x...
./script/demo.sh                                         # writes evidence/run-*.json
```

- **lREACT for the reactive contract.** Send SepETH from the deploying key to the Reactive faucet on Sepolia, `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434`.
- **Funding.** `REACTIVE_FUND` (lREACT, default 1) and `VAULT_FUND` (SepETH, default 0.02) set what each contract keeps for fees. The live run deployed with `REACTIVE_FUND=0`, then sent 0.265 lREACT to the contract (its `receive()` is payable), because Lasna reserves the worst-case gas on top of the value. The vault kept 0.0002 SepETH; Sepolia callbacks cost a few million wei each.
- **Callback gas.** Callbacks are requested with a 1,000,000 gas limit. On Sepolia in November 2026, `release()` needed about 250k gas (`eth_estimateGas` from the proxy), and with the proxy's own overhead a 400k limit failed with `CallbackFailure`.
- **Demo settings.** `WINDOW` (default 300 s) and `WILL_VALUE` (default 0.01 ETH) are adjustable; the live run used a 240-second window, 0.001 ETH and Cron100, which ticks about every 110 seconds on Lasna. Each reactive transaction cost about 0.01 lREACT on Lasna.
- **Real use.** A real deployment would use a window of months and Cron10000, about once every three hours.

## Limits

- **Plain ETH transfers.** These emit no logs, so Reactive can't see them. An owner who only ever moves plain ETH needs to call `ping()`, or set a window long enough to cover it.
- **Heirs that refuse ETH.** If the heir is a contract that rejects ETH, the release reverts. The reactive contract keeps retrying, and the owner can change the heir as long as they're alive.
- **Timing.** The warning and release fire on CRON ticks, so they can come up to one tick after the deadline. The vault's on-chain check means a release is never early.

License: MIT
