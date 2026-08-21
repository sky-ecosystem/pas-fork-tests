# PAS × Grove fork tests.
#
# The deploy script (script/DeployPAS.s.sol) is the single source of truth for the PAS
# deploy + Grove onboarding; the test only attaches to what it deployed. Both flows below run
# that script against a network, then run the tests against a fork of it.
#
# Local (anvil):
#   make test              # start an anvil mainnet fork, deploy+set up PAS, run the tests
#
# Tenderly Virtual TestNet (secrets in .env — see README):
#   make tenderly-up       # create a fresh mainnet-fork VNet (writes id + admin RPC to .env)
#   make tenderly-deploy   # fund accounts, deploy + set up PAS on the VNet
#   make tenderly-verify   # verify the freshly-deployed generator on the VNet explorer
#   make test-tenderly     # run the tests against a fork of the VNet
#   make tenderly-down     # delete the VNet

-include .env
export

DEPLOYER = $(shell cast wallet address --private-key $(shell cast keccak "pas-generator-deployer"))
GENERATOR = $(shell test -f deployments/deployment.json && python3 -c "import json;print(json.load(open('deployments/deployment.json'))['generator'])")
PAS_BEAM_STATE = 0x1A1879E66547F90bfF87D45A5b0335950E019E02

.PHONY: test tenderly-up tenderly-deploy tenderly-verify tenderly-share test-tenderly tenderly-down

test:
	./script/run-local.sh

tenderly-up:
	./script/tenderly.sh up

# Deploy without forge's --verify: the VNet chain id (73571) is not in forge's registry, so the
# built-in etherscan verifier rejects it. The generator is verified separately (tenderly-verify).
tenderly-deploy:
	./script/tenderly.sh fund
	forge script script/DeployPAS.s.sol \
		--rpc-url $(TENDERLY_RPC) --broadcast --slow --unlocked --sender $(DEPLOYER)

# Verify the only freshly-deployed contract (the generator) via Tenderly's Etherscan-compatible
# endpoint using the "custom" verifier (bypasses forge's chain registry). The PAS core is
# pre-deployed mainnet-verified code and shows as verified on the forked explorer.
tenderly-verify:
	forge verify-contract $(GENERATOR) \
		lib/pas-timelock-calldata-generator/src/TimelockCalldataGenerator.sol:TimelockCalldataGenerator \
		--chain 73571 --watch --verifier custom --verifier-url $(TENDERLY_RPC)/verify \
		--etherscan-api-key $(TENDERLY_ACCESS_KEY) --compiler-version 0.8.24 \
		--constructor-args $(shell cast abi-encode 'constructor(address)' $(PAS_BEAM_STATE))

tenderly-share:
	./script/tenderly.sh share

test-tenderly:
	DEPLOY_RPC=$(TENDERLY_RPC) forge test -vv

tenderly-down:
	./script/tenderly.sh down
