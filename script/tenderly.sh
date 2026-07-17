#!/usr/bin/env bash
# Tenderly Virtual TestNet lifecycle + funding helper.
#
#   ./script/tenderly.sh up     # create a fresh mainnet-fork VNet, write id + admin RPC to .env
#   ./script/tenderly.sh fund   # fund the deployer + governance accounts via the Tenderly faucet
#   ./script/tenderly.sh down   # delete the VNet
#
# Requires TENDERLY_ACCOUNT / TENDERLY_PROJECT / TENDERLY_ACCESS_KEY in the environment (.env).
set -euo pipefail

: "${TENDERLY_ACCOUNT:?set in .env}" "${TENDERLY_PROJECT:?set in .env}" "${TENDERLY_ACCESS_KEY:?set in .env}"

API="https://api.tenderly.co/api/v1/account/${TENDERLY_ACCOUNT}/project/${TENDERLY_PROJECT}/vnets"
CHAIN_ID=73571  # must match foundry.toml [etherscan] chain
ENV_FILE=".env"

# Deterministic deployer (matches the deploy script + test: keccak256("grove-pas-deployer")).
deployer() { cast wallet address --private-key "$(cast keccak "grove-pas-deployer")"; }

MCD_PAUSE_PROXY=0xBE8E3e3618f7474F8cB1d074A26afFef007E98FB
GROVE_SUBPROXY=0x1369f7b2b38c76B6478c0f0E66D94923421891Ba

case "${1:-}" in
  up)
    resp=$(curl -s -X POST -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" -H "Content-Type: application/json" "$API" -d "{
      \"slug\": \"grove-pas-fork-$(date +%s)\",
      \"display_name\": \"Grove PAS fork\",
      \"fork_config\": { \"network_id\": 1, \"block_number\": \"latest\" },
      \"virtual_network_config\": { \"chain_config\": { \"chain_id\": ${CHAIN_ID} } },
      \"sync_state_config\": { \"enabled\": false },
      \"explorer_page_config\": { \"enabled\": true, \"verification_visibility\": \"src\" }
    }")
    python3 - "$resp" "$ENV_FILE" <<'PY'
import sys, json, re
resp, env = sys.argv[1], sys.argv[2]
d = json.loads(resp)
if "id" not in d:
    sys.exit("Tenderly VNet create failed: " + resp[:400])
vid = d["id"]
rpc = next(r["url"] for r in d["rpcs"] if r["name"] == "Admin RPC")
s = open(env).read()
s = re.sub(r"export TENDERLY_VNET_ID=.*", f"export TENDERLY_VNET_ID={vid}", s)
s = re.sub(r"export TENDERLY_RPC=.*",     f"export TENDERLY_RPC={rpc}",     s)
open(env, "w").write(s)
chain = d["virtual_network_config"]["chain_config"]["chain_id"]
print(f"VNet up: id={vid} chain={chain}")
print("Wrote TENDERLY_VNET_ID and TENDERLY_RPC to .env")
PY
    ;;

  fund)
    : "${TENDERLY_RPC:?run 'tenderly.sh up' first}"
    for a in "$(deployer)" "$MCD_PAUSE_PROXY" "$GROVE_SUBPROXY"; do
      cast rpc tenderly_setBalance "$a" 0x21e19e0c9bab2400000 --rpc-url "$TENDERLY_RPC" >/dev/null
      echo "funded $a"
    done
    ;;

  down)
    : "${TENDERLY_VNET_ID:?nothing to delete (TENDERLY_VNET_ID unset)}"
    curl -s -X DELETE -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" "$API/${TENDERLY_VNET_ID}" >/dev/null
    echo "VNet ${TENDERLY_VNET_ID} deleted"
    ;;

  *)
    echo "usage: $0 {up|fund|down}" >&2; exit 1 ;;
esac
