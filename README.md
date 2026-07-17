# PAS fork tests

Foundry fork tests that verify [PAS](https://github.com/sky-ecosystem/pas) (Permissioned Action
System) can operate a Star's Diamond PAU allocation system.

A single script — `script/DeployPAS.s.sol` — deploys + fully sets up the PAS instance (BeamState,
Configurator, Timelock, PASMom) and the timelock calldata generator against a network (a local
anvil fork or a Tenderly Virtual TestNet), with impersonated senders and no private keys. The
tests then run against a fork of that network and only *attach* to the deployment (addresses from
`deployments/deployment.json`).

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
make tenderly-deploy   # fund accounts, deploy + set up PAS on the VNet, verify every contract
make test-tenderly     # run the tests against a fork of the VNet
make tenderly-down     # delete the VNet
```

Same script and same `deployments/deployment.json` as the local flow — only the target network
(`DEPLOY_RPC`) differs. Contracts are verified via Tenderly's Etherscan-compatible endpoint and
show up in the VNet explorer.
