#!/usr/bin/env bash
# Local flow: start an anvil mainnet fork, deploy + set up PAS on it (via the deploy script),
# then run the tests against that fork. anvil is torn down on exit.
#
# Requires ETH_RPC_URL (a mainnet archive/full node) in the environment (.env).
set -euo pipefail

: "${ETH_RPC_URL:?set in .env}"
PORT="${ANVIL_PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
DEPLOYER="$(cast wallet address --private-key "$(cast keccak "pas-generator-deployer")")"

MCD_PAUSE_PROXY=0xBE8E3e3618f7474F8cB1d074A26afFef007E98FB
GROVE_SUBPROXY=0x1369f7b2b38c76B6478c0f0E66D94923421891Ba
OSERO_SUBPROXY=0x24fdcd3bFA5C2553e05B2f9AD0365EBC296278D3

# Start anvil forking mainnet, with every account unlocked for impersonation.
anvil --fork-url "$ETH_RPC_URL" --auto-impersonate --silent --port "$PORT" &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 60); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 0.5; done

# Fund the deployer + impersonated governance accounts for gas.
for a in "$DEPLOYER" "$MCD_PAUSE_PROXY" "$GROVE_SUBPROXY" "$OSERO_SUBPROXY"; do
  cast rpc anvil_setBalance "$a" 0x21e19e0c9bab2400000 --rpc-url "$RPC" >/dev/null
done

# Deploy + set up PAS (writes deployments/deployment.json).
forge script script/DeployPAS.s.sol --rpc-url "$RPC" --broadcast --slow --unlocked --sender "$DEPLOYER"

# Run the tests against a fork of the anvil network, attaching to the deployment.
DEPLOY_RPC="$RPC" forge test -vv "$@"
