#!/usr/bin/env bash
# Tenderly Virtual TestNet lifecycle + funding helper.
#
#   ./script/tenderly.sh up     # create a fresh mainnet-fork VNet, write id + admin RPC to .env
#   ./script/tenderly.sh fund   # fund deployer + governance + operator accounts via the faucet
#   ./script/tenderly.sh rename NAME  # change the VNet dashboard display name
#   ./script/tenderly.sh share  # print the Public RPC + chain id to hand to collaborators
#   ./script/tenderly.sh down   # delete the VNet
#
# Requires TENDERLY_ACCOUNT / TENDERLY_PROJECT / TENDERLY_ACCESS_KEY in the environment (.env).
set -euo pipefail

: "${TENDERLY_ACCOUNT:?set in .env}" "${TENDERLY_PROJECT:?set in .env}" "${TENDERLY_ACCESS_KEY:?set in .env}"

API="https://api.tenderly.co/api/v1/account/${TENDERLY_ACCOUNT}/project/${TENDERLY_PROJECT}/vnets"
CHAIN_ID=73571  # VNet chain id (not in forge's registry; see foundry.toml note on verification)
ENV_FILE=".env"

# Deterministic deployer (matches the deploy script + test: keccak256("pas-generator-deployer")).
deployer() { cast wallet address --private-key "$(cast keccak "pas-generator-deployer")"; }

MCD_PAUSE_PROXY=0xBE8E3e3618f7474F8cB1d074A26afFef007E98FB
GROVE_SUBPROXY=0x1369f7b2b38c76B6478c0f0E66D94923421891Ba
OSERO_SUBPROXY=0x24fdcd3bFA5C2553e05B2f9AD0365EBC296278D3
# Operators others drive the VNet as (funded so collaborators holding these keys can transact).
CORE_COUNCIL=0xde5970370886813c95d84FB50f4D4E3a4e522C9a
CBEAM_GROVE=0x59882D0f63454f1053D63842D813aecb28Ed65c5
CBEAM_OSERO=0x7A71D18755acca7b725616d84d855D367277437E

case "${1:-}" in
  up)
    resp=$(curl -s -X POST -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" -H "Content-Type: application/json" "$API" -d "{
      \"slug\": \"pas-fork-$(date +%s)\",
      \"display_name\": \"PAS fork (Grove + Osero)\",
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
    for a in "$(deployer)" "$MCD_PAUSE_PROXY" "$GROVE_SUBPROXY" "$OSERO_SUBPROXY" \
             "$CORE_COUNCIL" "$CBEAM_GROVE" "$CBEAM_OSERO"; do
      cast rpc tenderly_setBalance "$a" 0x21e19e0c9bab2400000 --rpc-url "$TENDERLY_RPC" >/dev/null
      echo "funded $a"
    done
    ;;

  rename)
    # Change the VNet's dashboard display name: ./script/tenderly.sh rename "New name"
    : "${TENDERLY_VNET_ID:?run 'tenderly.sh up' first}" "${2:?usage: tenderly.sh rename \"New name\"}"
    curl -s -X PATCH -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" -H "Content-Type: application/json" \
      "${API}/${TENDERLY_VNET_ID}" -d "{\"display_name\": \"${2}\"}" >/dev/null
    echo "renamed VNet ${TENDERLY_VNET_ID} -> ${2}"
    ;;

  share)
    # Print what to hand to collaborators who hold the coreCouncil / cBEAM keys. Fetches the
    # Public RPC (safe to share) — never share the Admin RPC or TENDERLY_ACCESS_KEY.
    : "${TENDERLY_VNET_ID:?run 'tenderly.sh up' first}"
    resp=$(curl -s -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" "${API}/${TENDERLY_VNET_ID}")
    python3 - "$resp" <<'PY'
import sys, json
d = json.loads(sys.argv[1])
pub = next((r["url"] for r in d.get("rpcs", []) if r["name"] == "Public RPC"), "<none>")
chain = d.get("virtual_network_config", {}).get("chain_config", {}).get("chain_id")
print("Public RPC :", pub)
print("Chain ID   :", chain)
PY
    ;;

  down)
    : "${TENDERLY_VNET_ID:?nothing to delete (TENDERLY_VNET_ID unset)}"
    curl -s -X DELETE -H "X-Access-Key: ${TENDERLY_ACCESS_KEY}" "$API/${TENDERLY_VNET_ID}" >/dev/null
    echo "VNet ${TENDERLY_VNET_ID} deleted"
    ;;

  *)
    echo "usage: $0 {up|fund|rename|share|down}" >&2; exit 1 ;;
esac
