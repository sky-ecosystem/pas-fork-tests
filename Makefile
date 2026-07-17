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
#   make tenderly-deploy   # fund accounts, deploy + set up PAS on the VNet, verify all contracts
#   make test-tenderly     # run the tests against a fork of the VNet
#   make tenderly-down     # delete the VNet

-include .env
export

DEPLOYER = $(shell cast wallet address --private-key $(shell cast keccak "grove-pas-deployer"))

.PHONY: test tenderly-up tenderly-deploy test-tenderly tenderly-down

test:
	./script/run-local.sh

tenderly-up:
	./script/tenderly.sh up

tenderly-deploy:
	./script/tenderly.sh fund
	forge script script/DeployPAS.s.sol \
		--rpc-url $(TENDERLY_RPC) --broadcast --slow --unlocked --sender $(DEPLOYER) --verify

test-tenderly:
	DEPLOY_RPC=$(TENDERLY_RPC) forge test -vv

tenderly-down:
	./script/tenderly.sh down
