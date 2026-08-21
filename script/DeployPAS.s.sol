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
import { PASInit, InitCBeamConfig } from "pas/deploy/PASInit.sol";
import { PASAuthorizeInPAU }  from "pas/deploy/PASAuthorizeInPAU.sol";
import { TimelockCalldataGenerator } from "pas-timelock-calldata-generator/src/TimelockCalldataGenerator.sol";

// Attaches to the already-deployed PAS core (BeamState, Configurator, Timelock, PASMom — verified in
// the launch writeup) and simulates the 2026-08-27 launch spell against a mainnet fork: it runs the
// PASInit flow as MCD_PAUSE_PROXY (roles, chainlog, Mom, cBeam onboarding, hop/maxChange, and pausing
// the Timelock), then authorizes the Configurator on Grove's Diamond PAU as the Grove SubProxy. It
// also deploys the timelock calldata generator (the only fresh deployment). No rate-limit keys or
// controller actions are registered in BeamState: unlimited keys are protected by the Configurator's
// current-state lock, and bounded keys are governed by hop/maxChange off their live values.
//
// Beyond the Grove-only launch spell, this also onboards Osero (ALLOCATOR-PRYSM-A) as a second star
// — its own cBEAM, DPAU and SubProxy authorization — to exercise PAS operating multiple PAUs.
//
// Broadcast with impersonated (unlocked) senders — no private keys — e.g. on a Tenderly VNet:
//   forge script script/DeployPAS.s.sol --rpc-url $TENDERLY_RPC --broadcast --unlocked \
//     --sender <deployer> --verify --verifier-url $TENDERLY_RPC/verify/etherscan \
//     --etherscan-api-key $TENDERLY_ACCESS_KEY
//
// The deployer, MCD_PAUSE_PROXY and the Grove SubProxy must be funded first (Tenderly faucet / anvil).
// Deployed addresses are written to deployments/deployment.json for the fork test to attach to.
contract DeployGrovePAS is Script {

    address constant CHAINLOG = 0xdA0Ab1e0017DEbCd72Be8599041a2aa3bA7e740F;

    // Pre-deployed PAS core (mainnet, bare/pre-spell). Attach + simulate the launch spell.
    address constant PAS_BEAM_STATE   = 0x1A1879E66547F90bfF87D45A5b0335950E019E02;
    address constant PAS_CONFIGURATOR = 0xb7E61Df6CAb0A51E9A5dab1A7DD3f942dDe5b929;
    address constant PAS_TIMELOCK     = 0xB50a06Af02dDE44dB6EA7ee729403848c2B35293;
    address constant PAS_MOM          = 0xD44B8d01D5207aA792C666d0A712A1A161CD6171;

    // Grove Diamond PAU stack + governance (mainnet).
    address constant GROVE_SUBPROXY        = 0x1369f7b2b38c76B6478c0f0E66D94923421891Ba;
    address constant GROVE_CONTROLLER      = 0xbf83F5974B932c7D842254042717D6A2706CE5eE;
    address constant GROVE_RATE_LIMITS     = 0xE016Ae733A77Ba77E7907aAA749394Fc5e75C0e1;
    address constant GROVE_ACCESS_CONTROLS = 0x4F6d1704700cd494DD4cd9bF59c0C39DA1Bc9164;

    // Osero (ALLOCATOR-PRYSM-A) Diamond PAU stack + governance (mainnet). A second test star.
    address constant OSERO_SUBPROXY        = 0x24fdcd3bFA5C2553e05B2f9AD0365EBC296278D3;
    address constant OSERO_CONTROLLER      = 0x24169Afb34fAe4D4356BC54Bd80319131e35ca38;
    address constant OSERO_RATE_LIMITS     = 0xE9a78f34fe497e2186f81B8c014cd93B308BC62a;
    address constant OSERO_ACCESS_CONTROLS = 0x791D2a017532CfAD881c446e6bF93BbC3c0778b2;

    // PAS operators (test addresses). CORE_COUNCIL is shared; each star has its own cBEAM.
    address constant CORE_COUNCIL = 0xde5970370886813c95d84FB50f4D4E3a4e522C9a;
    address constant CBEAM_GROVE  = 0x59882D0f63454f1053D63842D813aecb28Ed65c5;
    address constant CBEAM_OSERO  = 0x7A71D18755acca7b725616d84d855D367277437E;

    // Launch parameters (BA Labs assessment for ALLOCATOR-GROVE-A, 18 Aug 2026).
    uint256 constant MIN_DELAY  = 14 days;   // Timelock minimum delay (paused at launch)
    uint256 constant HOP        = 57_600;    // 16 hours between successive increases
    uint256 constant MAX_CHANGE = 1.2e18;    // +20% max multiplier per eligible increase

    // Deterministic deployer for the generator (matches makeAddr in tooling).
    // makeAddr(name) == vm.addr(keccak256(name)).
    function _actor(string memory name) internal pure returns (address) {
        return vm.addr(uint256(keccak256(abi.encodePacked(name))));
    }

    function run() external {
        DssInstance memory dss = MCD.loadFromChainlog(CHAINLOG);
        address pauseProxy = dss.chainlog.getAddress("MCD_PAUSE_PROXY");

        address deployer = _actor("pas-generator-deployer");

        PASInstance memory pas = PASInstance({
            beamState:    PAS_BEAM_STATE,
            configurator: PAS_CONFIGURATOR,
            timelock:     PAS_TIMELOCK
        });

        // --- 1. Deploy the timelock calldata generator (as the deployer) ---
        vm.startBroadcast(deployer);
        TimelockCalldataGenerator generator = new TimelockCalldataGenerator(pas.beamState);
        vm.stopBroadcast();

        // --- 2. Simulate the launch spell (+ Osero) as the PAS owner (MCD_PAUSE_PROXY) ---
        address[] memory rateLimits = new address[](2);
        rateLimits[0] = GROVE_RATE_LIMITS;
        rateLimits[1] = OSERO_RATE_LIMITS;
        address[] memory controllers = new address[](2);
        controllers[0] = GROVE_CONTROLLER;
        controllers[1] = OSERO_CONTROLLER;

        InitCBeamConfig[] memory cBeams = new InitCBeamConfig[](2);
        cBeams[0] = InitCBeamConfig({ cBeam: CBEAM_GROVE, rateLimits: _one(GROVE_RATE_LIMITS), controllers: _one(GROVE_CONTROLLER) });
        cBeams[1] = InitCBeamConfig({ cBeam: CBEAM_OSERO, rateLimits: _one(OSERO_RATE_LIMITS), controllers: _one(OSERO_CONTROLLER) });

        vm.startBroadcast(pauseProxy);
        // Empty cancellers/pausers: with the Timelock paused, those roles only matter once unpaused.
        PASInit.init(pas, MIN_DELAY, CORE_COUNCIL, new address[](0), new address[](0));
        PASInit.addCoreToChainlog(dss, pas, "PAS_STATE", "PAS_CONFIGURATOR", "PAS_TIMELOCK");
        PASInit.initMom(dss, pas, PAS_MOM, "PAS_MOM");
        PASInit.initExtras(pas, HOP, MAX_CHANGE, rateLimits, controllers, cBeams);
        // No initLimitsAndControllerData: no rate-limit keys or controller actions are registered.
        PASInit.pauseTimelock(pas.timelock, pauseProxy); // launch with the Timelock paused
        vm.stopBroadcast();

        // --- 3. Authorize the Configurator on each PAU (as that star's SubProxy, the PAU admin) ---
        vm.startBroadcast(GROVE_SUBPROXY);
        PASAuthorizeInPAU.authorize(pas.configurator, GROVE_ACCESS_CONTROLS, GROVE_RATE_LIMITS);
        vm.stopBroadcast();

        vm.startBroadcast(OSERO_SUBPROXY);
        PASAuthorizeInPAU.authorize(pas.configurator, OSERO_ACCESS_CONTROLS, OSERO_RATE_LIMITS);
        vm.stopBroadcast();

        _writeDeployments(pas, PAS_MOM, address(generator));
    }

    // Single-element address array helper (keeps the cBeam config construction readable).
    function _one(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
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
