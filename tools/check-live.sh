#!/usr/bin/env bash
# Checks every onchain claim in the README against the live chains and prints PASS / FAIL / WAIT.
# No wallet, key or .env needed: it only reads. Needs Foundry (cast), jq and curl.
#
#   ./tools/check-live.sh                      # uses deployments/lasna.json and the newest evidence/run-*.json
#   ./tools/check-live.sh evidence/run-X.json  # a specific run
#
# SEPOLIA_RPC and LASNA_RPC can be overridden; the defaults are public endpoints.
set -uo pipefail
cd "$(dirname "$0")/.."
SEPOLIA_RPC=${SEPOLIA_RPC:-https://ethereum-sepolia-rpc.publicnode.com}
LASNA_RPC=${LASNA_RPC:-https://lasna-rpc.rnk.dev/}
D=deployments/lasna.json
RUN=${1:-$(ls -1 evidence/run-*.json 2>/dev/null | sort | tail -n 1)}

pass=0; fail=0; wait=0
say() { # status message
  case $1 in PASS) pass=$((pass + 1));; FAIL) fail=$((fail + 1));; WAIT) wait=$((wait + 1));; esac
  printf '%-4s  %s\n' "$1" "$2"
}
lc() { tr '[:upper:]' '[:lower:]'; }
topic() { cast keccak "$1" | lc; }

if [ ! -f "$D" ]; then say WAIT "deployments/lasna.json is not there yet (run script/deploy.sh)"; echo; echo "$pass pass, $fail fail, $wait waiting"; exit 0; fi
VAULT=$(jq -r .origin_and_destination.HeirloomVault $D)
ESCROW=$(jq -r .origin_and_destination.HeirloomEscrow $D)
TOKEN=$(jq -r .origin_and_destination.MockToken $D)
PROXY=$(jq -r .origin_and_destination.callback_proxy $D | lc)
REACTIVE=$(jq -r .reactive.HeirloomReactive $D)

echo "== Contracts"
for pair in "HeirloomVault|$VAULT|$SEPOLIA_RPC|Sepolia" "HeirloomEscrow|$ESCROW|$SEPOLIA_RPC|Sepolia" \
            "MockToken|$TOKEN|$SEPOLIA_RPC|Sepolia" "HeirloomReactive|$REACTIVE|$LASNA_RPC|Lasna"; do
  IFS='|' read -r name addr rpc chain <<<"$pair"
  code=$(cast code "$addr" --rpc-url "$rpc" 2>/dev/null || echo 0x)
  if [ "${#code}" -gt 2 ]; then say PASS "$name has code on $chain at $addr"; else say FAIL "$name has no code on $chain at $addr"; fi
done
[ "$(cast call "$VAULT" 'escrow()(address)' --rpc-url "$SEPOLIA_RPC" 2>/dev/null | lc)" = "$(echo "$ESCROW" | lc)" ] \
  && say PASS "the vault keeps heirs' ETH in its own escrow $ESCROW" || say FAIL "vault.escrow() is not $ESCROW"
[ "$(cast call "$REACTIVE" 'vault()(address)' --rpc-url "$LASNA_RPC" 2>/dev/null | lc)" = "$(echo "$VAULT" | lc)" ] \
  && say PASS "HeirloomReactive on Lasna watches this vault" || say FAIL "HeirloomReactive.vault() is not $VAULT"
[ "$(cast call "$REACTIVE" 'originChainId()(uint256)' --rpc-url "$LASNA_RPC" 2>/dev/null | awk '{print $1}')" = 11155111 ] \
  && say PASS "HeirloomReactive's origin chain is Ethereum Sepolia (11155111)" || say FAIL "HeirloomReactive.originChainId() is not 11155111"
# The vault has no getter for the sender it trusts, so ask it: a callback through the proxy that
# carries a stranger's address must revert with CallbackNotAuthorized(stranger, expected), and
# expected must be our HeirloomReactive.
probe=$(cast call --from "$PROXY" "$VAULT" 'warn(address,address)' 0x000000000000000000000000000000000000dEaD \
  0x000000000000000000000000000000000000bEEF --rpc-url "$SEPOLIA_RPC" 2>&1 | grep -o '0x4e4cd248[0-9a-fA-F]*' | lc)
[ -n "$probe" ] && [ "0x${probe: -40}" = "$(echo "$REACTIVE" | lc)" ] \
  && say PASS "the vault rejects a forged callback sender and only accepts HeirloomReactive's address" \
  || say FAIL "the vault did not name HeirloomReactive as the only accepted callback sender"

echo "== Source verification (Sourcify)"
for pair in "HeirloomVault:$VAULT:11155111" "HeirloomReactive:$REACTIVE:5318007"; do
  IFS=: read -r name addr chain <<<"$pair"
  m=$(curl -s -m 20 "https://sourcify.dev/server/v2/contract/$chain/$addr" | jq -r '.match // empty' 2>/dev/null)
  if [ -n "$m" ] && [ "$m" != null ]; then say PASS "$name source verified on Sourcify ($m)"; else say WAIT "$name not verified on Sourcify yet"; fi
done

echo "== Full loop (${RUN:-no run yet})"
if [ -z "$RUN" ] || [ ! -f "$RUN" ]; then
  say WAIT "no evidence/run-*.json yet (run script/demo.sh)"
else
  OWNER=$(jq -r .owner "$RUN" | lc); HEIR=$(jq -r .heir "$RUN" | lc)
  pad() { printf '0x%064s' "${1#0x}" | tr ' ' 0; }
  prev=0
  # step  tx-key  expected vault event  description
  while IFS='|' read -r key ev what; do
    tx=$(jq -r ".$key // empty" "$RUN")
    if [ -z "$tx" ]; then say WAIT "$what: no tx in $RUN"; continue; fi
    r=$(cast receipt "$tx" --json --rpc-url "$SEPOLIA_RPC" 2>/dev/null)
    if [ -z "$r" ] || [ "$(jq -r .status <<<"$r")" != 0x1 ]; then say FAIL "$what: tx $tx is missing or reverted"; continue; fi
    bn=$(( $(jq -r .blockNumber <<<"$r") ))
    order="block $bn"; [ "$bn" -lt "$prev" ] && { say FAIL "$what: block $bn comes before the previous step"; continue; }
    prev=$bn
    if [ -n "$ev" ]; then
      t=$(topic "$ev")
      n=$(jq --arg v "$(echo "$VAULT" | lc)" --arg t "$t" --arg o "$(pad "$OWNER")" \
        '[.logs[] | select((.address | ascii_downcase) == $v and (.topics[0] | ascii_downcase) == $t and (.topics[1] | ascii_downcase) == $o)] | length' <<<"$r")
      if [ "$n" -lt 1 ]; then say FAIL "$what: tx $tx has no ${ev%%(*} for the owner"; continue; fi
    fi
    case $key in
      callbacks.*)
        to=$(jq -r .to <<<"$r" | lc)
        if [ "$to" = "$PROXY" ]; then say PASS "$what: $tx ($order), delivered through the callback proxy"; else say FAIL "$what: $tx was sent to $to, not the callback proxy"; fi ;;
      *) say PASS "$what: $tx ($order)" ;;
    esac
  done <<'STEPS'
origin.createWill|WillCreated(address,address,uint64,uint256)|1 owner locks ETH for the heir (origin tx)
callbacks.warn|InactivityWarning(address,address,uint64)|2 Reactive warns after 80% of the window in silence
origin.outsideTransfer||3 owner sends a token, outside the vault (origin tx)
callbacks.revived|Revived(address,uint64)|4 Reactive saw that transfer and revived the will
callbacks.warn2|InactivityWarning(address,address,uint64)|5 silence again: second warning
callbacks.release|Released(address,address,uint256)|6 full window in silence: ETH released to the heir
STEPS
  rel=$(jq -r '.callbacks.release // empty' "$RUN")
  if [ -n "$rel" ]; then
    r=$(cast receipt "$rel" --json --rpc-url "$SEPOLIA_RPC" 2>/dev/null)
    got=$(jq -r --arg t "$(topic 'Released(address,address,uint256)')" '[.logs[] | select((.topics[0] | ascii_downcase) == $t)][0] | (.topics[2] | ascii_downcase) + " " + .data' <<<"$r")
    [ "${got%% *}" = "$(pad "$HEIR")" ] && say PASS "the release paid the heir $HEIR ($(cast from-wei "$(cast to-dec "${got##* }")") ETH)" \
      || say FAIL "the Released event does not name the heir $HEIR"
    stage=$(cast call "$VAULT" 'wills(address)(address,uint64,uint64,uint8,uint256)' "$OWNER" --rpc-url "$SEPOLIA_RPC" 2>/dev/null | sed -n 4p)
    [ "$stage" = 3 ] && say PASS "the vault now shows the will as Released" || say FAIL "the vault's will stage is '$stage', not Released (3)"
  fi
  # Reactive transactions on Lasna, recorded from lasna.reactscan.net: each must exist, succeed and
  # name HeirloomReactive in a log (its own event, or the system contract's subscription / callback
  # request event for it).
  txs=$(jq -r '(.reactive // {}) | to_entries[] | select(.value | test("^0x[0-9a-fA-F]{64}$")) | "\(.key) \(.value)"' "$RUN")
  if [ -z "$txs" ]; then
    say WAIT "Lasna react txs not recorded in $RUN yet (https://lasna.reactscan.net/address/$REACTIVE)"
  else
    while read -r k v; do
      v=$(printf '%s' "$v" | tr -d '\r') # jq on Windows ends lines with CRLF
      r=""
      for try in 1 2 3 4; do # the public Lasna RPC rate-limits bursts
        r=$(cast receipt "$v" --json --rpc-url "$LASNA_RPC" </dev/null 2>/dev/null) && [ -n "$r" ] && break
        sleep $((try * 2))
      done
      if [ -z "$r" ]; then say FAIL "Lasna react tx $k: $v not found on Lasna"; continue; fi
      st=$(jq -r .status <<<"$r")
      hit=$(jq --arg a "$(echo "$REACTIVE" | lc)" --arg p "$(pad "$REACTIVE" | lc)" '[.logs[]? | select((.address | ascii_downcase) == $a or ((.topics // []) | map(ascii_downcase) | index($p)) != null)] | length' <<<"$r")
      if [ "$st" = 0x1 ] && [ "$hit" -gt 0 ]; then say PASS "Lasna react tx $k: https://lasna.reactscan.net/tx/$v"
      else say FAIL "Lasna react tx $k: $v (status $st, $hit logs naming HeirloomReactive)"; fi
    done <<<"$txs"
  fi
fi
echo
echo "Callback sender the vault trusts (Reactive writes it into each callback's first argument): $REACTIVE"
echo "$pass pass, $fail fail, $wait waiting"
[ "$fail" -eq 0 ]
