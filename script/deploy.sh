#!/usr/bin/env bash
# Deploys Heirloom: HeirloomVault (+ escrow) and MockToken on Ethereum Sepolia, HeirloomReactive on
# Reactive Lasna, then writes deployments/lasna.json. Needs Foundry (forge, cast) and jq.
#
#   export SEPOLIA_RPC=...            # any Sepolia RPC
#   export LASNA_RPC=https://lasna-rpc.rnk.dev/
#   export PRIVATE_KEY=0x...          # one key for both chains (it becomes the RVM id)
#   export SEPOLIA_CALLBACK_PROXY=... # Sepolia callback proxy, https://dev.reactive.network/origins-and-destinations
#   ./script/deploy.sh
#
# Testnet REACT (lREACT): send SepETH from the same key to the Reactive faucet on Sepolia,
# 0x9b9BB25f1A81078C544C829c5EB7822d747Cf434 (100 lREACT per SepETH, max 5 SepETH per tx).
set -euo pipefail
: "${SEPOLIA_RPC:?}" "${LASNA_RPC:?}" "${PRIVATE_KEY:?}" "${SEPOLIA_CALLBACK_PROXY:?}"
MIN_WINDOW=${MIN_WINDOW:-60}
CRON_TOPIC=${CRON_TOPIC:-0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687} # Cron10, ~1 min
SEPOLIA_ID=11155111

create() { # rpc contract value args...
  local rpc=$1 c=$2 v=$3; shift 3
  forge create --broadcast --json --rpc-url "$rpc" --private-key "$PRIVATE_KEY" --value "$v" "$c" ${1:+--constructor-args "$@"} | jq -r .deployedTo
}

VAULT=$(create "$SEPOLIA_RPC" src/HeirloomVault.sol:HeirloomVault 0.02ether "$SEPOLIA_CALLBACK_PROXY" "$MIN_WINDOW")
TOKEN=$(create "$SEPOLIA_RPC" src/mocks/MockToken.sol:MockToken 0)
ESCROW=$(cast call "$VAULT" "escrow()(address)" --rpc-url "$SEPOLIA_RPC")
REACTIVE=$(create "$LASNA_RPC" src/HeirloomReactive.sol:HeirloomReactive 1ether "$SEPOLIA_ID" "$VAULT" "$CRON_TOPIC")
DEPLOYER=$(cast wallet address --private-key "$PRIVATE_KEY")

mkdir -p deployments
jq -n --arg v "$VAULT" --arg e "$ESCROW" --arg t "$TOKEN" --arg r "$REACTIVE" --arg d "$DEPLOYER" \
  --arg p "$SEPOLIA_CALLBACK_PROXY" --arg c "$CRON_TOPIC" \
  '{origin_and_destination:{chain:"Ethereum Sepolia",chain_id:11155111,HeirloomVault:$v,HeirloomEscrow:$e,MockToken:$t,callback_proxy:$p},
    reactive:{chain:"Reactive Lasna",chain_id:5318007,HeirloomReactive:$r,cron_topic:$c},rvm_id:$d}' > deployments/lasna.json
cat deployments/lasna.json
