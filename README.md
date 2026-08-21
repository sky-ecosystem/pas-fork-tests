# PAS fork tests

Foundry fork tests that verify [PAS](https://github.com/sky-ecosystem/pas) (Permissioned Action
System) can operate a Star's Diamond PAU allocation system.

A single script — `script/DeployPAS.s.sol` — attaches to the pre-deployed PAS core (BeamState,
Configurator, Timelock, PASMom) and simulates the launch spell against a network (a local anvil
fork or a Tenderly Virtual TestNet), with impersonated senders and no private keys: it runs the
PASInit flow as the pause proxy (roles, chainlog, Mom, cBEAM onboarding, hop/maxChange, and pausing
the Timelock), authorizes the Configurator on each star's Diamond PAU as that star's SubProxy, and
deploys the timelock calldata generator. Launch params mirror ALLOCATOR-GROVE-A (minDelay 14d, hop
16h, maxChange +20%, Timelock paused; no rate-limit keys registered in BeamState). Two stars are
onboarded — Grove (ALLOCATOR-GROVE-A) and Osero (ALLOCATOR-PRYSM-A) — each with its own cBEAM and
PAU, to exercise PAS operating multiple PAUs. The tests then run against a fork of that network and
only *attach* to the deployment (addresses from `deployments/deployment.json`).

## Setup

```bash
git clone --recurse-submodules <this repo>   # or: git submodule update --init --recursive
export ETH_RPC_URL="https://eth-mainnet.g.alchemy.com/v2/<key>"   # a mainnet archive/full node
```

## Run locally (anvil)

```bash
make test
```

Starts an anvil mainnet fork, deploys + sets up PAS on it, runs the tests against it, and tears
anvil down.

## Run on a Tenderly Virtual TestNet (persistent + verified)

Add your Tenderly credentials to `.env` (gitignored — never commit it):

```bash
export TENDERLY_ACCOUNT=<account-slug>
export TENDERLY_PROJECT=<project-slug>
export TENDERLY_ACCESS_KEY=<access-key>
```

```bash
make tenderly-up       # create a fresh mainnet-fork VNet (writes its id + RPC to .env)
make tenderly-deploy   # fund accounts, deploy + set up PAS on the VNet
make tenderly-verify   # verify the freshly-deployed generator on the VNet explorer
make test-tenderly     # run the tests against a fork of the VNet
make tenderly-down     # delete the VNet
```

The VNet chain id (73571) is not in forge's registry, so the built-in `--verify` / `[etherscan]`
path rejects it. Verification is therefore a separate step (`tenderly-verify`) using the "custom"
verifier against Tenderly's Etherscan-compatible `/verify` endpoint. Only the generator is deployed
fresh; the PAS core is pre-deployed mainnet-verified code and already shows as verified on the
forked explorer.

Same script and same `deployments/deployment.json` as the local flow — only the target network
(`DEPLOY_RPC`) differs. Contracts are verified via Tenderly's Etherscan-compatible endpoint and
show up in the VNet explorer.
