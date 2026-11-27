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
    R->>R: self-callback: subscribe Transfer(from = owner, any contract)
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
    V-->>R: Released → stop tracking, unsubscribe
```

**`HeirloomReactive`** (Lasna) runs the logic. The other contracts just carry out what it decides.
- **Subscriptions.** It subscribes to the vault's `WillCreated`, `WillUpdated`, `Heartbeat`, `WillCancelled` and `Released` events, and to a Reactive CRON topic.
- **Per-owner watch.** When a will is created, the ReactVM asks its own Reactive Network copy, through a self-callback, to add a subscription to `Transfer(from = owner)` on *any* contract (`address(0)`). It drops that subscription when the will ends.
- **Clock.** It keeps each owner's `lastSeen`. Only transfers *sent* by the owner count; tokens anyone sends *to* the owner don't.
- **CRON scan.** On each tick it checks wills with a rotating cursor, 20 per tick, so any number of wills is covered. It warns at 80% of the window and releases at 100%. If a release doesn't go through, it retries every quarter window.
- **Syncing the vault.** It tells the vault about outside activity right away when a will has been warned. Otherwise it does so at most once per quarter window, which keeps callback fees bounded.

**`HeirloomVault`** (Sepolia) holds the wills and receives the callbacks.
- **Who can call back.** A callback must come through the callback proxy (`authorizedSenderOnly`) and carry our RVM id (`rvmIdOnly`).
- **On-chain re-check.** `release()` checks the deadline again on-chain. A wrong, replayed or early callback can't pay out; the vault just emits `ReleaseSkipped`.
- **Owner actions.** The owner can `ping()`, `deposit()`, `updateWill()` or `cancel()` at any time. Each of these counts as proof of life.

**`HeirloomEscrow`** holds the heirs' ETH, separate from the vault's own balance. The vault's balance pays Reactive's callback fees through `pay()`, so a fee can never come out of an inheritance.

## Judging criteria

| Criterion | Where to look |
|---|---|
| **Execution** | `deployments/lasna.json` (addresses), `evidence/` (origin tx → Lasna react tx → Sepolia callback tx for warn, revive and release), and the demo video. |
| **Integration** | The reactive contract does the real work: it holds all the per-owner state and the time logic, and it adds and drops its own subscriptions. Remove it and the vault can't release at all. Following an owner's transfers across *every* contract is something only Reactive's event subscriptions can do. |
| **Usefulness** | Inheritance in self-custody is a real, unsolved gap. You set it up once and never think about it again, because normal wallet use keeps it alive. |
| **Craft** | Ten end-to-end tests run the whole loop on an in-process EVM, with a relay standing in for Reactive. They cover warning, revive by an outside transfer, incoming transfers ignored, forged and early callbacks rejected, release of the exact amount, fee/escrow separation, `ping()`/`cancel()`, and many wills. |

## Run the tests

```bash
npm install
git clone --depth 1 https://github.com/Reactive-Network/reactive-lib lib/reactive-lib
npm test            # compiles with solc-js and runs test/js/loop.test.mjs
```

The tests run without Foundry or a network. `test/js/loop.test.mjs` deploys all the contracts. A small relay stands in for Reactive Network:
- It feeds origin logs to `react()`.
- It only forwards the `Transfer` subscriptions the contract asked for.
- It injects CRON ticks.
- It delivers each `Callback` from a proxy account, with the RVM id written into the first argument, the way Reactive does.

## Deploy and run the live demo

```bash
forge install Reactive-Network/reactive-lib --no-git    # or the git clone above
export SEPOLIA_RPC=... LASNA_RPC=https://lasna-rpc.rnk.dev/ PRIVATE_KEY=0x... SEPOLIA_CALLBACK_PROXY=0x...
./script/deploy.sh                                       # writes deployments/lasna.json
export OWNER_KEY=0x... HEIR=0x...
./script/demo.sh                                         # writes evidence/run-*.json
```

- **lREACT for the reactive contract.** Send SepETH from the deploying key to the Reactive faucet on Sepolia, `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434`.
- **Demo settings.** The demo uses a 180-second window and Cron10, which ticks about once a minute, so the whole loop takes about 7 minutes.
- **Real use.** A real deployment would use a window of months and Cron10000, about once a day.

## Limits

- **Plain ETH transfers.** These emit no logs, so Reactive can't see them. An owner who only ever moves plain ETH needs to call `ping()`, or set a window long enough to cover it.
- **Heirs that refuse ETH.** If the heir is a contract that rejects ETH, the release reverts. The reactive contract keeps retrying, and the owner can change the heir as long as they're alive.
- **Timing.** The warning and release fire on CRON ticks, so they can come up to one tick after the deadline. The vault's on-chain check means a release is never early.

License: MIT
