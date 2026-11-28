#!/usr/bin/env bash
# Deploys Heirloom in Reactive's documented order (omni model): HeirloomReactive on Reactive Lasna,
# then HeirloomVault (+ escrow) with the reactive contract's address and MockToken on Ethereum
# Sepolia, then binds the vault on the reactive contract (setVault subscribes to the vault's
# events). Writes deployments/lasna.json. Needs Foundry (forge, cast) and jq.
#
#   export SEPOLIA_RPC=...            # any Sepolia RPC
#   export LASNA_RPC=https://lasna-rpc.rnk.dev/
#   export PRIVATE_KEY=0x...          # one key for both chains
#   export SEPOLIA_CALLBACK_PROXY=... # Sepolia callback proxy, https://dev.reactive.network/origins-and-destinations
#   ./script/deploy.sh
#
# Testnet REACT (lREACT): send SepETH from the same key to the Reactive faucet on Sepolia,
# 0x9b9BB25f1A81078C544C829c5EB7822d747Cf434 (100 lREACT per SepETH, max 5 SepETH per tx).
set -euo pipefail
: "${SEPOLIA_RPC:?}" "${LASNA_RPC:?}" "${PRIVATE_KEY:?}" "${SEPOLIA_CALLBACK_PROXY:?}"
MIN_WINDOW=${MIN_WINDOW:-60}
CRON_TOPIC=${CRON_TOPIC:-0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70} # Cron100, ~100 blocks
SEPOLIA_ID=11155111
VAULT_FUND=${VAULT_FUND:-0.02ether}       # SepETH kept in the vault for callback fees
REACTIVE_FUND=${REACTIVE_FUND:-1ether}    # lREACT kept in the reactive contract for its reactive transactions

create() { # rpc contract value args...
  local rpc=$1 c=$2 v=$3; shift 3
  forge create --broadcast --json --rpc-url "$rpc" --private-key "$PRIVATE_KEY" --value "$v" "$c" ${1:+--constructor-args "$@"} | jq -r .deployedTo
}

REACTIVE=$(create "$LASNA_RPC" src/HeirloomReactive.sol:HeirloomReactive "$REACTIVE_FUND" "$SEPOLIA_ID" "$CRON_TOPIC")
VAULT=$(create "$SEPOLIA_RPC" src/HeirloomVault.sol:HeirloomVault "$VAULT_FUND" "$SEPOLIA_CALLBACK_PROXY" "$REACTIVE" "$MIN_WINDOW")
TOKEN=$(create "$SEPOLIA_RPC" src/mocks/MockToken.sol:MockToken 0)
ESCROW=$(cast call "$VAULT" "escrow()(address)" --rpc-url "$SEPOLIA_RPC")
BIND=$(cast send --json --rpc-url "$LASNA_RPC" --private-key "$PRIVATE_KEY" "$REACTIVE" "setVault(address)" "$VAULT" | jq -r .transactionHash)
DEPLOYER=$(cast wallet address --private-key "$PRIVATE_KEY")

mkdir -p deployments
jq -n --arg v "$VAULT" --arg e "$ESCROW" --arg t "$TOKEN" --arg r "$REACTIVE" --arg d "$DEPLOYER" \
  --arg p "$SEPOLIA_CALLBACK_PROXY" --arg c "$CRON_TOPIC" --arg b "$BIND" \
  '{origin_and_destination:{chain:"Ethereum Sepolia",chain_id:11155111,HeirloomVault:$v,HeirloomEscrow:$e,MockToken:$t,callback_proxy:$p},
    reactive:{chain:"Reactive Lasna",chain_id:5318007,HeirloomReactive:$r,cron_topic:$c,setVault_tx:$b},deployer:$d}' > deployments/lasna.json
cat deployments/lasna.json
