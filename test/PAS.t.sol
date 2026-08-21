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

import "dss-test/DssTest.sol";
import { MCD, DssInstance } from "dss-test/MCD.sol";

// --- PAS (consumed as the lib/pas submodule) ---
import { PASInit }     from "pas/deploy/PASInit.sol"; // for the Role enum only
import { BeamState }   from "pas/src/BeamState.sol";
import { Configurator} from "pas/src/Configurator.sol";
import { Timelock }    from "pas/src/timelock/Timelock.sol";
import { PASMom }      from "pas/src/PASMom.sol";

// --- Timelock calldata generator (consumed as the lib/pas-timelock-calldata-generator submodule) ---
import { TimelockCalldataGenerator } from "pas-timelock-calldata-generator/src/TimelockCalldataGenerator.sol";

// ---------------------------------------------------------------------------
// External interfaces (deployed mainnet contracts)
// ---------------------------------------------------------------------------

// OZ-style AccessControls that gates the Diamond PAU controller facets.
interface AccessControlsLike {
    function hasRole(bytes32 role, address account) external view returns (bool);
}

// Diamond PAU RateLimits (the contract the PAS Configurator writes to via setRateLimit).
interface RateLimitsLike {
    struct RateLimitData {
        uint256 maxAmount;
        uint256 slope;
        uint256 lastAmount;
        uint256 lastUpdated;
    }
    function hasRole(bytes32 role, address account) external view returns (bool);
    function getRateLimitData(bytes32 key) external view returns (RateLimitData memory);
}

interface AllocatorVaultLike {
    function wards(address) external view returns (uint256);
}

// The Grove Diamond PAU controller: a diamond exposing its facet functions under namespaced
// (`usds_`, `psm_`, `basin_`, ...) selectors. Grove's venues are the USDS, PSM and Basin facets.
// The one DEFAULT_ADMIN_ROLE controller action exercised here is usds_setVault (observable via
// usds_vault()).
interface GroveControllerLike {
    function usds_setVault(address vault) external;
    function usds_vault() external view returns (address);
    function usds_mintRateLimitKey() external view returns (bytes32);
    function basin_getWithdrawRateLimitKey(address basin, address asset) external view returns (bytes32);
}

// ===========================================================================
// Fork test: PAS operating the Grove Diamond PAU (USDS / PSM / Basin facets).
//
// script/DeployPAS.s.sol attaches to the pre-deployed PAS core and simulates the launch spell
// (Grove onboarding + Configurator authorization + Timelock paused) against a network — a local
// anvil fork or a Tenderly Virtual TestNet. This test forks that network (DEPLOY_RPC), attaches to
// the contracts (deployments/deployment.json), and drives the already-configured PAS. Run via
// `make test` (anvil) or `make test-tenderly`.
//
// The launch state mirrors ALLOCATOR-GROVE-A: minDelay 14d, hop 16h, maxChange +20%, Timelock
// paused (DELAYED actions go through a core spell / the pause proxy until a later unpause).
// ===========================================================================
contract GrovePASForkTest is DssTest {

    // --- Sky Core ---
    address constant CHAINLOG = 0xdA0Ab1e0017DEbCd72Be8599041a2aa3bA7e740F;
    bytes32 constant OZ_DEFAULT_ADMIN_ROLE = bytes32(0);

    // --- Deployed Grove Diamond PAU stack + governance ---
    address constant GROVE_SUBPROXY        = 0x1369f7b2b38c76B6478c0f0E66D94923421891Ba;
    address constant GROVE_CONTROLLER      = 0xbf83F5974B932c7D842254042717D6A2706CE5eE;
    address constant GROVE_RATE_LIMITS     = 0xE016Ae733A77Ba77E7907aAA749394Fc5e75C0e1;
    address constant GROVE_ACCESS_CONTROLS = 0x4F6d1704700cd494DD4cd9bF59c0C39DA1Bc9164;
    address constant GROVE_ALM_PROXY       = 0x0DcD9298e163dFD3c0B5b00F0d9093C36e40A153;
    address constant GROVE_VAULT           = 0xf739a30c74927dc6cFA3B67E4933872a1FC5F4EB; // ALLOCATOR-GROVE-A vault

    // --- Deployed Osero (ALLOCATOR-PRYSM-A) Diamond PAU stack (second test star) ---
    address constant OSERO_CONTROLLER      = 0x24169Afb34fAe4D4356BC54Bd80319131e35ca38;
    address constant OSERO_RATE_LIMITS     = 0xE9a78f34fe497e2186f81B8c014cd93B308BC62a;
    address constant OSERO_ACCESS_CONTROLS = 0x791D2a017532CfAD881c446e6bF93BbC3c0778b2;
    address constant OSERO_ALM_PROXY       = 0x6d370e359e9cbd0Fd35Bb38fAF705D84238CB884;
    address constant OSERO_VAULT           = 0x146181Aa9B362EaEC2eC3aDd7429a06D53B43d1a; // ALLOCATOR-PRYSM-A vault

    // A Basin instance + asset, for the unlimited Basin-withdraw rate-limit key checked in the tests.
    address constant JTRSY_BASIN = 0xf08943f817e1F902dEbC884c7B19Ea5764594Ac9;
    address constant USDS        = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;

    // Dummy vault for the usds_setVault controller-action test (must be non-zero).
    address constant TEST_VAULT  = address(0xBEEF);

    // Launch parameters (BA Labs assessment for ALLOCATOR-GROVE-A).
    uint256 constant MIN_DELAY  = 14 days;
    uint256 constant HOP        = 57_600;  // 16 hours
    uint256 constant MAX_CHANGE = 1.2e18;  // +20% per hop

    // --- Live handles ---
    DssInstance  dss;
    address      pauseProxy; // Sky Core MCD_PAUSE_PROXY (PAS owner)
    address      chief;      // MCD_ADM (PASMom authority)

    // --- PAS instance (deployed + set up by script/DeployPAS.s.sol; attached in setUp) ---
    BeamState    beamState;
    Configurator configurator;
    Timelock     timelock;
    PASMom       mom;
    TimelockCalldataGenerator generator; // encodes BeamState payloads + Timelock.scheduleBatch calldata

    // --- PAS actors (fixed launch addresses; must match the deploy script's) ---
    address coreCouncil = 0xde5970370886813c95d84FB50f4D4E3a4e522C9a; // proposer/canceller + IMMEDIATE role
    address cBeam       = 0x59882D0f63454f1053D63842D813aecb28Ed65c5; // Grove cBEAM operator
    address cBeamOsero  = 0x7A71D18755acca7b725616d84d855D367277437E; // Osero cBEAM operator

    // USDS mint rate-limit key: a bounded key set on both stars' RateLimits (the key value is the same
    // keccak256("LIMIT_USDS_MINT") on every controller; the data is per-RateLimits).
    bytes32 mintKey;

    // Fork the network the PAS was set up on (DEPLOY_RPC) and attach to the instance + generator
    // that script/DeployPAS.s.sol configured there. The deploy script is the single source of truth
    // for the attach/init/onboard/authorize/pause steps; the tests only drive the configured PAS.
    function setUp() public {
        vm.createSelectFork(vm.envString("DEPLOY_RPC"));
        dss = MCD.loadFromChainlog(CHAINLOG);
        pauseProxy = dss.chainlog.getAddress("MCD_PAUSE_PROXY");
        chief      = dss.chainlog.getAddress("MCD_ADM");

        string memory j = vm.readFile("deployments/deployment.json");
        beamState    = BeamState(vm.parseJsonAddress(j, ".beamState"));
        configurator = Configurator(vm.parseJsonAddress(j, ".configurator"));
        timelock     = Timelock(payable(vm.parseJsonAddress(j, ".timelock")));
        mom          = PASMom(vm.parseJsonAddress(j, ".mom"));
        generator    = TimelockCalldataGenerator(vm.parseJsonAddress(j, ".generator"));

        mintKey = GroveControllerLike(GROVE_CONTROLLER).usds_mintRateLimitKey();

        // Sanity: Grove's PAU is onboarded, the Configurator is authorized, and the Timelock launched paused.
        assertEq(AllocatorVaultLike(GROVE_VAULT).wards(GROVE_ALM_PROXY), 1, "setUp/pau-not-onboarded");
        assertGt(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, 0, "setUp/mint-rate-limit-not-set");
        assertTrue(AccessControlsLike(GROVE_ACCESS_CONTROLS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "setUp/configurator-not-authorized");
        assertTrue(timelock.paused(), "setUp/timelock-not-paused");

        // Sanity: Osero's PAU (the second star) is onboarded and its Configurator authorized too.
        assertEq(AllocatorVaultLike(OSERO_VAULT).wards(OSERO_ALM_PROXY), 1, "setUp/osero-pau-not-onboarded");
        assertTrue(AccessControlsLike(OSERO_ACCESS_CONTROLS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "setUp/osero-configurator-not-authorized");
    }

    function _setVaultAction(address vault) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(GroveControllerLike.usds_setVault.selector, vault);
    }

    // Whitelist the usds_setVault(vault) controller action. addInitControllerActions is a DELAYED
    // action; with the Timelock paused at launch it is reached through a core spell — here the pause
    // proxy (a BeamState ward) directly, which is the realistic launch path.
    function _whitelistSetVault(address vault) internal {
        vm.prank(pauseProxy);
        beamState.addInitControllerActions(_setVaultAction(vault), GROVE_CONTROLLER);
    }

    function testPASWiredAndPausedAtLaunch() public view {
        assertEq(address(configurator.beamState()), address(beamState), "configurator -> beamState");
        assertEq(address(mom.beamState()), address(beamState), "mom -> beamState");
        assertEq(address(mom.timelock()), address(timelock), "mom -> timelock");
        assertEq(mom.owner(), pauseProxy, "mom owner == pause proxy");
        assertEq(mom.authority(), chief, "mom authority == MCD_ADM");
        assertEq(beamState.wards(address(mom)), 1, "mom ward on beamState");

        assertTrue(timelock.paused(), "timelock paused at launch");
        assertEq(timelock.getMinDelay(), MIN_DELAY, "minDelay 14d");
        assertTrue(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), pauseProxy), "pause proxy timelock admin");
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), coreCouncil), "coreCouncil proposer");
        assertTrue(timelock.hasRole(timelock.PAUSER_ROLE(), address(mom)), "mom pauser");
        assertTrue(beamState.hasUserRole(address(timelock), uint8(PASInit.Role.DELAYED)), "timelock DELAYED");
        assertTrue(beamState.hasUserRole(coreCouncil, uint8(PASInit.Role.IMMEDIATE)), "coreCouncil IMMEDIATE");
    }

    function testConfiguratorAuthorizedOnPAU() public view {
        assertTrue(AccessControlsLike(GROVE_ACCESS_CONTROLS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "configurator admin on AccessControls");
        assertTrue(RateLimitsLike(GROVE_RATE_LIMITS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "configurator admin on RateLimits");
    }

    function testCBeamOnboarded() public view {
        assertEq(beamState.cBeams(cBeam), 1, "cBeam registered");
        assertEq(beamState.rateLimits(GROVE_RATE_LIMITS), 1, "rateLimits registered");
        assertEq(beamState.controllers(GROVE_CONTROLLER), 1, "controller registered");
        assertEq(beamState.rateLimitsCBeams(GROVE_RATE_LIMITS, cBeam), 1, "cBeam <-> rateLimits");
        assertEq(beamState.controllersCBeams(GROVE_CONTROLLER, cBeam), 1, "cBeam <-> controller");
        assertEq(beamState.getHop(GROVE_RATE_LIMITS), HOP, "hop (fallback) set");
        assertEq(beamState.getMaxChange(GROVE_RATE_LIMITS), MAX_CHANGE, "maxChange (fallback) set");
    }

    // The headline test: a cBeam drives the real Grove PAU through PAS.
    function testCBeamOperatesPAU() public {
        RateLimitsLike.RateLimitData memory before = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey);
        uint256 newMax = before.maxAmount / 2;
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, newMax, before.slope);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, newMax, "rate limit decreased on real PAU");

        // Whitelist the action (core-spell path), then the cBeam can call it.
        _whitelistSetVault(TEST_VAULT);
        vm.prank(cBeam);
        configurator.callControllerAction(GROVE_CONTROLLER, _setVaultAction(TEST_VAULT));
        assertEq(GroveControllerLike(GROVE_CONTROLLER).usds_vault(), TEST_VAULT, "vault set on real controller");
    }

    // A rate-limit increase (within maxChange) is gated by the hop. The bounded key is unregistered
    // (no BeamState default), so each increase must stay within +20% of the current value.
    function testCBeamRateLimitIncrease() public {
        uint256 slope = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).slope;

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_000_000e18, slope); // decrease

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_200_000e18, slope); // +10%, starts hop clock

        vm.prank(cBeam);
        vm.expectRevert("Configurator/increment-too-soon");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_300_000e18, slope);

        vm.warp(block.timestamp + HOP);
        vm.prank(cBeam);
        vm.expectRevert("Configurator/exceeds-max-amount");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_750_000e18, slope); // +25% > 20%

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_600_000e18, slope); // +18% <= 20%
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, 2_600_000e18, "increase applied after hop");
    }

    // Emergency stop through PASMom blocks cBeam operations; a restart runs through the core-spell
    // path (the pause proxy, a BeamState ward) since the Timelock is paused at launch.
    function testPASMomEmergencyStopBlocksCBeam() public {
        _whitelistSetVault(TEST_VAULT);

        vm.prank(pauseProxy);
        mom.stop();
        assertTrue(beamState.stopped(), "beamState stopped");

        vm.prank(cBeam);
        vm.expectRevert("Configurator/stopped");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 1, 1);

        vm.prank(cBeam);
        vm.expectRevert("Configurator/stopped");
        configurator.callControllerAction(GROVE_CONTROLLER, _setVaultAction(TEST_VAULT));

        // Restart via the pause proxy (start() is a ward/DELAYED action; the Timelock is paused).
        vm.prank(pauseProxy);
        beamState.start();
        assertFalse(beamState.stopped(), "beamState restarted");

        vm.prank(cBeam);
        configurator.callControllerAction(GROVE_CONTROLLER, _setVaultAction(TEST_VAULT));
        assertEq(GroveControllerLike(GROVE_CONTROLLER).usds_vault(), TEST_VAULT, "action works after restart");
    }

    // With the Timelock paused at launch, DELAYED actions cannot be scheduled — they require a core
    // spell until a later unpause. The generator still encodes the (rejected) scheduleBatch calldata.
    function testTimelockPausedBlocksScheduling() public {
        assertTrue(timelock.paused(), "timelock paused");

        bytes[] memory payloads = new bytes[](1);
        payloads[0] = generator.addCBeam(makeAddr("cBeam2"));
        bytes memory scheduleCalldata = generator.scheduleBatch(payloads, bytes32(0), keccak256("blocked"), MIN_DELAY);

        vm.prank(coreCouncil);
        (bool ok,) = address(timelock).call(scheduleCalldata);
        assertFalse(ok, "scheduling must be blocked while paused");
    }

    // The post-launch operational state: once governance unpauses the Timelock (a later core spell),
    // the DELAYED path works end-to-end — coreCouncil schedules a BeamState action via the generator
    // and, after minDelay, anyone can execute it.
    function testTimelockOperationalAfterUnpause() public {
        address cBeam2 = makeAddr("cBeam2");
        assertEq(beamState.cBeams(cBeam2), 0, "cBeam2 not registered yet");

        // Unpause via the admin (pause proxy), as a later core spell would.
        vm.prank(pauseProxy);
        timelock.unpause();
        assertFalse(timelock.paused(), "timelock unpaused");

        // Schedule addCBeam(cBeam2) through the Timelock, encoded by the generator.
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = generator.addCBeam(cBeam2);
        bytes32 salt = keccak256("addCBeam2");
        bytes memory scheduleCalldata = generator.scheduleBatch(payloads, bytes32(0), salt, MIN_DELAY);
        vm.prank(coreCouncil);
        (bool ok,) = address(timelock).call(scheduleCalldata);
        require(ok, "schedule-failed");

        // After minDelay, execution is permissionless (EXECUTOR_ROLE == address(0)).
        address[] memory targets = new address[](1);
        targets[0] = address(beamState);
        bytes32 op = timelock.hashOperationBatch(targets, new uint256[](1), payloads, bytes32(0), salt);
        vm.warp(block.timestamp + MIN_DELAY);
        Timelock.Operation memory o = timelock.getOperation(op);
        timelock.executeBatch(o.targets, o.values, o.payloads, o.predecessor, o.salt);

        assertEq(beamState.cBeams(cBeam2), 1, "cBeam2 registered via timelock");
    }

    // The coreCouncil can perform IMMEDIATE actions directly (no timelock/spell) — e.g. the emergency
    // removal of a compromised cBEAM's pairings, which immediately blocks it from operating.
    function testCoreCouncilCanRemoveCBeam() public {
        vm.startPrank(coreCouncil);
        beamState.unsetCBeamForRateLimits(GROVE_RATE_LIMITS, cBeam);
        beamState.unsetCBeamForController(GROVE_CONTROLLER, cBeam);
        vm.stopPrank();

        assertEq(beamState.rateLimitsCBeams(GROVE_RATE_LIMITS, cBeam), 0, "cBeam <-> rateLimits removed");
        vm.prank(cBeam);
        vm.expectRevert("Configurator/not-authorized-ratelimits-cBeam");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 1, 0);
    }

    // The cBeam can manage a bounded rate-limit key on the real RateLimits via a decrease.
    function testCBeamManagesBoundedKey() public {
        RateLimitsLike.RateLimitData memory d = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey);
        assertGt(d.maxAmount, 0, "bounded key not set on PAU");
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, d.maxAmount / 2, d.slope);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, d.maxAmount / 2, "bounded key not decreased");
    }

    // A Grove unlimited key (a Basin withdraw key) is (max, 0) on the live PAU but is NOT registered
    // in BeamState. The Configurator's current-state lock still protects it: the cBeam cannot reduce
    // it to a finite value, only re-set it unlimited. This is exactly the "no registration needed"
    // protection.
    function testCBeamCannotReduceUnregisteredUnlimitedKey() public {
        bytes32 key = GroveControllerLike(GROVE_CONTROLLER).basin_getWithdrawRateLimitKey(JTRSY_BASIN, USDS);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(key).maxAmount, type(uint256).max, "key not unlimited on PAU");
        BeamState.DefaultRateLimits memory def = beamState.getInitRateLimits(key, GROVE_RATE_LIMITS);
        assertEq(def.maxAmount, 0, "key unexpectedly registered (maxAmount)");
        assertEq(def.slope, 0, "key unexpectedly registered (slope)");

        // A finite value is rejected by the current-state lock...
        vm.prank(cBeam);
        vm.expectRevert("Configurator/unlimited-incorrect-params");
        configurator.setRateLimit(GROVE_RATE_LIMITS, key, 1_000_000e18, 0);

        // ...only re-setting it unlimited is allowed.
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, key, type(uint256).max, 0);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(key).maxAmount, type(uint256).max, "unlimited not preserved");
    }

    // --- Osero (second star) ---------------------------------------------------------------------

    function testOseroCBeamOnboarded() public view {
        assertEq(beamState.cBeams(cBeamOsero), 1, "osero cBeam registered");
        assertEq(beamState.rateLimits(OSERO_RATE_LIMITS), 1, "osero rateLimits registered");
        assertEq(beamState.controllers(OSERO_CONTROLLER), 1, "osero controller registered");
        assertEq(beamState.rateLimitsCBeams(OSERO_RATE_LIMITS, cBeamOsero), 1, "osero cBeam <-> rateLimits");
        assertEq(beamState.controllersCBeams(OSERO_CONTROLLER, cBeamOsero), 1, "osero cBeam <-> controller");
    }

    function testConfiguratorAuthorizedOnOseroPAU() public view {
        assertTrue(AccessControlsLike(OSERO_ACCESS_CONTROLS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "configurator admin on Osero AccessControls");
        assertTrue(RateLimitsLike(OSERO_RATE_LIMITS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "configurator admin on Osero RateLimits");
    }

    // The Osero cBeam drives the real Osero PAU through the same PAS/Configurator.
    function testOseroCBeamOperatesPAU() public {
        RateLimitsLike.RateLimitData memory before = RateLimitsLike(OSERO_RATE_LIMITS).getRateLimitData(mintKey);
        assertGt(before.maxAmount, 0, "osero bounded key not set on PAU");
        uint256 newMax = before.maxAmount / 2;
        vm.prank(cBeamOsero);
        configurator.setRateLimit(OSERO_RATE_LIMITS, mintKey, newMax, before.slope);
        assertEq(RateLimitsLike(OSERO_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, newMax, "osero rate limit decreased on real PAU");
    }

    // Each cBeam is scoped to its own star: the Grove cBeam cannot operate Osero's PAU, and vice versa.
    function testCBeamsAreStarScoped() public {
        vm.prank(cBeam); // Grove cBeam on Osero's RateLimits
        vm.expectRevert("Configurator/not-authorized-ratelimits-cBeam");
        configurator.setRateLimit(OSERO_RATE_LIMITS, mintKey, 1, 0);

        vm.prank(cBeamOsero); // Osero cBeam on Grove's RateLimits
        vm.expectRevert("Configurator/not-authorized-ratelimits-cBeam");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 1, 0);
    }
}
