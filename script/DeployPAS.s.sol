// SPDX-FileCopyrightText: © 2026 Dai Foundation <www.daifoundation.org>
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { MCD, DssInstance } from "dss-test/MCD.sol";

import { PASInstance }        from "pas/deploy/PASInstance.sol";
import { PASDeploy }          from "pas/deploy/PASDeploy.sol";
import { PASInit, InitCBeamConfig, InitRateLimitConfig, InitControllerActionConfig } from "pas/deploy/PASInit.sol";
import { PASAuthorizeInPAU }  from "pas/deploy/PASAuthorizeInPAU.sol";
import { BeamState }          from "pas/src/BeamState.sol";
import { PASMom }             from "pas/src/PASMom.sol";
import { TimelockCalldataGenerator } from "pas-timelock-calldata-generator/src/TimelockCalldataGenerator.sol";

interface GroveControllerLike {
    function usds_mintRateLimitKey() external view returns (bytes32);
    function basin_getWithdrawRateLimitKey(address basin, address asset) external view returns (bytes32);
}

// Deploys a PAS instance (BeamState, Configurator, Timelock, PASMom) + the timelock calldata
// generator onto a network (intended: a Tenderly Virtual TestNet forked from mainnet), and runs
// the full onboarding for Grove's Diamond PAU — exactly the setup the fork test performs in-memory.
//
// Broadcast with impersonated (unlocked) senders — no private keys — e.g. on a Tenderly VNet:
//   forge script script/DeployPAS.s.sol --rpc-url $TENDERLY_RPC --broadcast --unlocked \
//     --sender <deployer> --verify --verifier-url $TENDERLY_RPC/verify/etherscan \
//     --etherscan-api-key $TENDERLY_ACCESS_KEY
//
// The deployer, MCD_PAUSE_PROXY and the Grove SubProxy must be funded first (Tenderly faucet).
// Deployed addresses are written to deployments/tenderly.json for the fork test to attach to.
contract DeployGrovePAS is Script {

    address constant CHAINLOG = 0xdA0Ab1e0017DEbCd72Be8599041a2aa3bA7e740F;

    // Grove Diamond PAU stack + governance (mainnet).
    address constant GROVE_SUBPROXY        = 0x1369f7b2b38c76B6478c0f0E66D94923421891Ba;
    address constant GROVE_CONTROLLER      = 0xbf83F5974B932c7D842254042717D6A2706CE5eE;
    address constant GROVE_RATE_LIMITS     = 0xE016Ae733A77Ba77E7907aAA749394Fc5e75C0e1;
    address constant GROVE_ACCESS_CONTROLS = 0x4F6d1704700cd494DD4cd9bF59c0C39DA1Bc9164;

    // Grove Basin instances + assets (for the unlimited Basin withdraw rate-limit keys).
    address constant JTRSY_BASIN = 0xf08943f817e1F902dEbC884c7B19Ea5764594Ac9;
    address constant BUIDL_BASIN = 0xCBa428fB052B365557DAf52b744DFfF20d5FbEdD;
    address constant USDS        = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address constant USDC        = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    uint256 constant MIN_DELAY = 1 days;

    // Deterministic addresses matching the fork test's makeAddr(...) values, so the test can prank
    // them against a fork of the deployed network. makeAddr(name) == vm.addr(keccak256(name)).
    function _actor(string memory name) internal pure returns (address) {
        return vm.addr(uint256(keccak256(abi.encodePacked(name))));
    }

    function run() external {
        DssInstance memory dss = MCD.loadFromChainlog(CHAINLOG);
        address pauseProxy = dss.chainlog.getAddress("MCD_PAUSE_PROXY");

        address deployer    = _actor("grove-pas-deployer");
        address coreCouncil = _actor("coreCouncil");
        address cBeam       = _actor("cBeam");

        // --- 1. Deploy the PAS instance + generator (as the deployer) ---
        vm.startBroadcast(deployer);
        PASInstance memory pas = PASDeploy.deploy(deployer, pauseProxy, MIN_DELAY);
        address mom = PASDeploy.deployMom(pauseProxy, pas.beamState, pas.timelock);
        TimelockCalldataGenerator generator = new TimelockCalldataGenerator(pas.beamState);
        vm.stopBroadcast();

        // --- 2. Init + wire + onboard the cBeam (as the PAS owner, MCD_PAUSE_PROXY) ---
        address[] memory cancellers = new address[](1);
        cancellers[0] = _actor("canceller");
        address[] memory pausers = new address[](1);
        pausers[0] = _actor("pauser");

        address[] memory rateLimits = new address[](1);
        rateLimits[0] = GROVE_RATE_LIMITS;
        address[] memory controllers = new address[](1);
        controllers[0] = GROVE_CONTROLLER;

        InitCBeamConfig[] memory cBeams = new InitCBeamConfig[](1);
        cBeams[0] = InitCBeamConfig({ cBeam: cBeam, rateLimits: rateLimits, controllers: controllers });

        InitRateLimitConfig[] memory rlConfigs = _unlimitedKeyConfigs();

        vm.startBroadcast(pauseProxy);
        PASInit.init(pas, MIN_DELAY, coreCouncil, cancellers, pausers);
        PASInit.addCoreToChainlog(dss, pas, "PAS_STATE", "PAS_CONFIGURATOR", "PAS_TIMELOCK");
        PASInit.initMom(dss, pas, mom, "PAS_MOM");
        PASInit.initExtras(pas, 1 days, 1.1e18, rateLimits, controllers, cBeams); // hop 1d, maxChange +10%
        PASInit.initLimitsAndControllerData(pas, rlConfigs, new InitControllerActionConfig[](0));
        vm.stopBroadcast();

        // --- 3. Authorize the Configurator on the PAU (as the Grove SubProxy, the PAU admin) ---
        vm.startBroadcast(GROVE_SUBPROXY);
        PASAuthorizeInPAU.authorize(pas.configurator, GROVE_ACCESS_CONTROLS, GROVE_RATE_LIMITS);
        vm.stopBroadcast();

        _writeDeployments(pas, mom, address(generator));
    }

    // The Basin withdraw keys (JTRSY/BUIDL x USDS/USDC), registered (max, 0) so the cBeam can't
    // reduce the unlimited caps (advised although the cbeam is permissioned actor).
    function _unlimitedKeyConfigs() internal view returns (InitRateLimitConfig[] memory rlConfigs) {
        GroveControllerLike c = GroveControllerLike(GROVE_CONTROLLER);
        rlConfigs = new InitRateLimitConfig[](4);
        rlConfigs[0] = InitRateLimitConfig({ key: c.basin_getWithdrawRateLimitKey(JTRSY_BASIN, USDS), rateLimits: GROVE_RATE_LIMITS, maxAmount: type(uint256).max, slope: 0 });
        rlConfigs[1] = InitRateLimitConfig({ key: c.basin_getWithdrawRateLimitKey(JTRSY_BASIN, USDC), rateLimits: GROVE_RATE_LIMITS, maxAmount: type(uint256).max, slope: 0 });
        rlConfigs[2] = InitRateLimitConfig({ key: c.basin_getWithdrawRateLimitKey(BUIDL_BASIN, USDS), rateLimits: GROVE_RATE_LIMITS, maxAmount: type(uint256).max, slope: 0 });
        rlConfigs[3] = InitRateLimitConfig({ key: c.basin_getWithdrawRateLimitKey(BUIDL_BASIN, USDC), rateLimits: GROVE_RATE_LIMITS, maxAmount: type(uint256).max, slope: 0 });
    }

    function _writeDeployments(PASInstance memory pas, address mom, address generator) internal {
        string memory json = "deployment";
        vm.serializeAddress(json, "beamState",    pas.beamState);
        vm.serializeAddress(json, "configurator", pas.configurator);
        vm.serializeAddress(json, "timelock",     pas.timelock);
        vm.serializeAddress(json, "mom",          mom);
        string memory out = vm.serializeAddress(json, "generator", generator);
        vm.writeJson(out, "deployments/deployment.json");
    }
}
