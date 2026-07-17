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
// The one DEFAULT_ADMIN_ROLE controller action available is usds_setVault (observable via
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
// The PAS instance is deployed + set up (Grove onboarding + Configurator authorization) by
// script/DeployPAS.s.sol against a network — a local anvil fork or a Tenderly Virtual
// TestNet. This test forks that network (DEPLOY_RPC), attaches to the deployed contracts
// (deployments/deployment.json), and drives the already-configured PAU. Run via `make test`
// (anvil) or `make test-tenderly`.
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

    // A Basin instance + asset, for the unlimited Basin-withdraw rate-limit key checked in the tests.
    address constant JTRSY_BASIN = 0xf08943f817e1F902dEbC884c7B19Ea5764594Ac9;
    address constant USDS        = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;

    // Dummy vaults for the usds_setVault controller-action test (must be non-zero).
    address constant TEST_VAULT  = address(0xBEEF);
    address constant OTHER_VAULT = address(0xCAFE);

    uint256 constant MIN_DELAY = 1 days;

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

    // --- PAS actors (deterministic; must match the deploy script's) ---
    address coreCouncil = makeAddr("coreCouncil"); // proposer/canceller + IMMEDIATE role
    address cBeam       = makeAddr("cBeam");

    bytes32 mintKey; // USDS mint rate-limit key (a bounded key, used by the hop and bounded-key tests)

    // Fork the network the PAS was deployed to (DEPLOY_RPC: a local anvil fork or a Tenderly
    // Virtual TestNet) and attach to the PAS instance + generator that script/DeployPAS.s.sol
    // deployed and set up there (addresses from deployments/deployment.json). The deploy script is
    // the single source of truth for the deploy/init/onboard/authorize steps; the tests only drive
    // the already-configured PAS. Run via `make test` (anvil) or `make test-tenderly`.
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

        // Sanity: Grove's PAU is onboarded, and the PAS has been deployed + authorized by the script.
        assertEq(AllocatorVaultLike(GROVE_VAULT).wards(GROVE_ALM_PROXY), 1, "setUp/pau-not-onboarded");
        assertGt(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, 0, "setUp/mint-rate-limit-not-set");
        assertTrue(AccessControlsLike(GROVE_ACCESS_CONTROLS).hasRole(OZ_DEFAULT_ADMIN_ROLE, address(configurator)), "setUp/configurator-not-authorized");
    }

    // Schedule a single BeamState `payload` through the Timelock, using the generator to encode
    // the Timelock.scheduleBatch calldata the proposer submits. Returns the operation id.
    function _schedule(bytes memory payload, bytes32 predecessor, string memory saltSeed) internal returns (bytes32) {
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = payload;
        bytes32 salt = keccak256(bytes(saltSeed));

        bytes memory scheduleCalldata = generator.scheduleBatch(payloads, predecessor, salt, MIN_DELAY);
        vm.prank(coreCouncil);
        (bool ok,) = address(timelock).call(scheduleCalldata);
        require(ok, "schedule-failed");

        address[] memory targets = new address[](1);
        targets[0] = address(beamState);
        return timelock.hashOperationBatch(targets, new uint256[](1), payloads, predecessor, salt);
    }

    function _setVaultAction(address vault) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(GroveControllerLike.usds_setVault.selector, vault);
    }

    // Whitelist the usds_setVault(vault) controller action via the timelock (the DELAYED-role
    // path) — the realistic way an action becomes callable, rather than baked into onboarding.
    // The generator encodes the BeamState payload (addInitControllerActions wrapping the
    // usds_setVault calldata).
    function _whitelistSetVault(address vault) internal {
        bytes32 op = _schedule(generator.usds_setVault(vault, GROVE_CONTROLLER), bytes32(0), "whitelist-action");
        vm.warp(block.timestamp + MIN_DELAY);
        Timelock.Operation memory o = timelock.getOperation(op);
        timelock.executeBatch(o.targets, o.values, o.payloads, o.predecessor, o.salt);
    }

    function testPASDeployedAndWired() public view {
        assertTrue(address(beamState) != address(0) && address(configurator) != address(0) && address(timelock) != address(0), "pas deployed");
        assertEq(address(configurator.beamState()), address(beamState), "configurator -> beamState");
        assertEq(address(mom.beamState()), address(beamState), "mom -> beamState");
        assertEq(address(mom.timelock()), address(timelock), "mom -> timelock");
        assertEq(mom.owner(), pauseProxy, "mom owner == pause proxy");
        assertEq(mom.authority(), chief, "mom authority == MCD_ADM");
        assertEq(beamState.wards(address(mom)), 1, "mom ward on beamState");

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
        // No controller action is whitelisted at onboarding (done later via the timelock).
        assertEq(beamState.getHop(GROVE_RATE_LIMITS), 1 days, "hop (fallback) set");
        assertEq(beamState.getMaxChange(GROVE_RATE_LIMITS), 1.1e18, "maxChange (fallback) set");
    }

    // The headline test: a cBeam drives the real Grove PAU through PAS.
    function testCBeamOperatesPAU() public {
        RateLimitsLike.RateLimitData memory before = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey);
        uint256 newMax = before.maxAmount / 2;
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, newMax, before.slope);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, newMax, "rate limit decreased on real PAU");

        // Whitelist the action via the timelock, then the cBeam can call it.
        _whitelistSetVault(TEST_VAULT);
        vm.prank(cBeam);
        configurator.callControllerAction(GROVE_CONTROLLER, _setVaultAction(TEST_VAULT));
        assertEq(GroveControllerLike(GROVE_CONTROLLER).usds_vault(), TEST_VAULT, "vault set on real controller");
    }

    // A rate-limit increase (within maxChange) is gated by the hop. The bounded key is
    // unregistered (no default ceiling), so each increase must stay within +10% of current.
    function testCBeamRateLimitIncrease() public {
        uint256 slope = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).slope;

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_000_000e18, slope); // decrease

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_100_000e18, slope); // +5%, starts hop clock

        vm.prank(cBeam);
        vm.expectRevert("Configurator/increment-too-soon");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_200_000e18, slope);

        vm.warp(block.timestamp + 1 days);
        vm.prank(cBeam);
        vm.expectRevert("Configurator/exceeds-max-amount");
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_400_000e18, slope); // +14% > 10%

        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, 2_200_000e18, slope);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, 2_200_000e18, "increase applied after hop");
    }



    // Emergency stop through PASMom blocks cBeam operations; a restart requires the timelock.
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

        bytes32 startOp = _schedule(generator.start(), bytes32(0), "restart");
        vm.warp(block.timestamp + MIN_DELAY);
        Timelock.Operation memory op = timelock.getOperation(startOp);
        timelock.executeBatch(op.targets, op.values, op.payloads, op.predecessor, op.salt);
        assertFalse(beamState.stopped(), "beamState restarted");

        vm.prank(cBeam);
        configurator.callControllerAction(GROVE_CONTROLLER, _setVaultAction(TEST_VAULT));
        assertEq(GroveControllerLike(GROVE_CONTROLLER).usds_vault(), TEST_VAULT, "action works after restart");
    }

    function testPASMomCanPauseTimelock() public {
        vm.prank(pauseProxy);
        mom.pause();
        assertTrue(timelock.paused(), "timelock paused");

        bytes[] memory payloads = new bytes[](1);
        payloads[0] = generator.addCBeam(cBeam);
        bytes memory scheduleCalldata = generator.scheduleBatch(payloads, bytes32(0), keccak256("blocked"), MIN_DELAY);

        vm.prank(coreCouncil);
        (bool ok,) = address(timelock).call(scheduleCalldata);
        assertFalse(ok, "scheduling must be blocked while paused");
    }

    // The timelock (DELAYED role) path can reconfigure BeamState — tested, not relied on.
    function testTimelockCanConfigureBeamState() public {
        address cBeam2 = makeAddr("cBeam2");
        assertEq(beamState.cBeams(cBeam2), 0, "cBeam2 not registered yet");

        bytes32 op = _schedule(generator.addCBeam(cBeam2), bytes32(0), "addCBeam2");
        vm.warp(block.timestamp + MIN_DELAY);
        Timelock.Operation memory o = timelock.getOperation(op);
        timelock.executeBatch(o.targets, o.values, o.payloads, o.predecessor, o.salt);

        assertEq(beamState.cBeams(cBeam2), 1, "cBeam2 registered via timelock");
    }

    // The cBeam can manage a bounded rate-limit key Grove's spell configured (here: usds mint)
    // on the real RateLimits via a decrease.
    function testCBeamManagesBoundedKey() public {
        RateLimitsLike.RateLimitData memory d = RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey);
        assertGt(d.maxAmount, 0, "bounded key not set on PAU");
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, mintKey, d.maxAmount / 2, d.slope);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(mintKey).maxAmount, d.maxAmount / 2, "bounded key not decreased");
    }

    // A Grove unlimited key (a Basin withdraw key, registered as (max, 0)) is locked unlimited:
    // the cBeam cannot reduce it to a finite value, only re-set it unlimited.
    function testCBeamCannotReduceUnlimitedKey() public {
        bytes32 key = GroveControllerLike(GROVE_CONTROLLER).basin_getWithdrawRateLimitKey(JTRSY_BASIN, USDS);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(key).maxAmount, type(uint256).max, "key not unlimited on PAU");

        // A finite value is rejected...
        vm.prank(cBeam);
        vm.expectRevert("Configurator/unlimited-incorrect-params");
        configurator.setRateLimit(GROVE_RATE_LIMITS, key, 1_000_000e18, 0);

        // ...only re-setting it unlimited is allowed.
        vm.prank(cBeam);
        configurator.setRateLimit(GROVE_RATE_LIMITS, key, type(uint256).max, 0);
        assertEq(RateLimitsLike(GROVE_RATE_LIMITS).getRateLimitData(key).maxAmount, type(uint256).max, "unlimited not preserved");
    }
}
