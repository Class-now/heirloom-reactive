#!/usr/bin/env bash
# Runs the live demo on Sepolia + Lasna and records every transaction in evidence/run-<date>.json.
# Uses deployments/lasna.json. OWNER_KEY and HEIR are separate from the deployer.
#
#   export SEPOLIA_RPC=... LASNA_RPC=https://lasna-rpc.rnk.dev/ OWNER_KEY=0x... HEIR=0x...
#   ./script/demo.sh
#
# Timeline with a 300 s window and Cron100 (a tick every ~100 blocks, about 110 s on Lasna):
#   t=0     createWill (origin tx)            -> Lasna react tx (tracking, Transfer subscription, CRON on)
#   t≈330   first CRON tick past 80%          -> warn callback on Sepolia  (InactivityWarning)
#   t≈340   owner sends 1 HDT to someone      -> Lasna react tx -> recordActivity callback (Revived)
#   t≈660   CRON tick past 80% again          -> warn callback
#   t≈770   CRON tick past 100%               -> release callback (Released, heir paid; CRON off)
set -euo pipefail
: "${SEPOLIA_RPC:?}" "${LASNA_RPC:?}" "${OWNER_KEY:?}" "${HEIR:?}"
D=deployments/lasna.json
VAULT=$(jq -r .origin_and_destination.HeirloomVault $D)
TOKEN=$(jq -r .origin_and_destination.MockToken $D)
REACTIVE=$(jq -r .reactive.HeirloomReactive $D)
WINDOW=${WINDOW:-300}
WILL_VALUE=${WILL_VALUE:-0.01ether}
OWNER=$(cast wallet address --private-key "$OWNER_KEY")
OUT=evidence/run-$(date -u +%Y%m%dT%H%M%SZ).json
mkdir -p evidence
send() { cast send --json --rpc-url "$SEPOLIA_RPC" --private-key "$OWNER_KEY" "$@" | jq -r .transactionHash; }
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "${OUT%.json}.log" >&2; }

log "owner $OWNER heir $HEIR vault $VAULT reactive $REACTIVE"
T1=$(send "$VAULT" "createWill(address,uint64)" "$HEIR" "$WINDOW" --value "$WILL_VALUE"); log "createWill $T1"
T2=$(send "$TOKEN" "mint(address,uint256)" "$OWNER" 100ether); log "mint $T2"

wait_event() { # topic label
  local topic=$1 from; from=$(cast block-number --rpc-url "$SEPOLIA_RPC")
  for _ in $(seq 1 120); do
    local tx; tx=$(cast logs --json --rpc-url "$SEPOLIA_RPC" --from-block "$from" --address "$VAULT" "$topic" | jq -r '.[0].transactionHash // empty')
    if [ -n "$tx" ]; then log "$2 $tx"; echo "$tx"; return; fi
    sleep 5
  done
  log "timeout waiting for $2"; return 1
}
W1=$(wait_event "InactivityWarning(address,address,uint64)" "callback warn")
T3=$(send "$TOKEN" "transfer(address,uint256)" 0x000000000000000000000000000000000000dEaD 1ether); log "outside transfer $T3"
R1=$(wait_event "Revived(address,uint64)" "callback recordActivity (revived)")
W2=$(wait_event "InactivityWarning(address,address,uint64)" "callback warn #2")
R2=$(wait_event "Released(address,address,uint256)" "callback release")

jq -n --arg owner "$OWNER" --arg heir "$HEIR" --arg t1 "$T1" --arg t3 "$T3" --arg w1 "$W1" --arg r1 "$R1" --arg w2 "$W2" --arg r2 "$R2" \
  '{owner:$owner,heir:$heir,origin:{createWill:$t1,outsideTransfer:$t3},callbacks:{warn:$w1,revived:$r1,warn2:$w2,release:$r2},
    reactive:{},note:"Fill .reactive (track_on_WillCreated, cron_warn, transfer_revive, cron_warn2, cron_release, drop_on_Released) with the Lasna react tx hashes from https://lasna.reactscan.net (match by time); tools/check-live.sh checks each one"}' > "$OUT"
cat "$OUT"
