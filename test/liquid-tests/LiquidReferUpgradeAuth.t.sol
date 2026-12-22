// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import {LiquidRefer} from "@etherfi/deposits/LiquidRefer.sol";
import "@etherfi/governance/RoleRegistry.sol";
import "@etherfi/utils/UUPSProxy.sol";

/// @notice LiquidRefer upgrades go through the upgrade timelock; the owner keeps pause and whitelist (audit 1.4).
contract LiquidReferUpgradeAuthTest is Test {
    address internal owner = makeAddr("owner");
    address internal upgradeTimelock = makeAddr("upgradeTimelock");
    address internal teller = makeAddr("teller");

    RoleRegistry internal roleRegistry;
    LiquidRefer internal liquidRefer;

    function setUp() public {
        RoleRegistry rrImpl = new RoleRegistry(address(0xdead));
        roleRegistry = RoleRegistry(address(new UUPSProxy(
            address(rrImpl), abi.encodeWithSelector(RoleRegistry.initialize.selector, owner)
        )));
        bytes32 role = roleRegistry.UPGRADE_TIMELOCK_ROLE();
        vm.prank(owner);
        roleRegistry.grantRole(role, upgradeTimelock);

        LiquidRefer impl = new LiquidRefer(address(roleRegistry));
        liquidRefer = LiquidRefer(address(new UUPSProxy(
            address(impl), abi.encodeWithSelector(LiquidRefer.initialize.selector, owner)
        )));
    }

    function test_upgrade_revertsForOwner() public {
        LiquidRefer newImpl = new LiquidRefer(address(roleRegistry));
        vm.prank(owner);
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        liquidRefer.upgradeTo(address(newImpl));
    }

    function test_upgrade_revertsForAnyone() public {
        LiquidRefer newImpl = new LiquidRefer(address(roleRegistry));
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        liquidRefer.upgradeTo(address(newImpl));
    }

    function test_upgrade_succeedsForUpgradeTimelock() public {
        LiquidRefer newImpl = new LiquidRefer(address(roleRegistry));
        vm.prank(upgradeTimelock);
        liquidRefer.upgradeTo(address(newImpl));
        assertEq(liquidRefer.getImplementation(), address(newImpl));
        assertEq(liquidRefer.owner(), owner, "owner kept");
    }

    function test_ownerKeepsPauseAndWhitelist() public {
        vm.startPrank(owner);
        liquidRefer.toggleWhiteList(teller, true);
        liquidRefer.pause();
        vm.stopPrank();
        assertTrue(liquidRefer.tellerWhiteList(teller));
        assertTrue(liquidRefer.paused());

        vm.prank(owner);
        liquidRefer.unpause();
        assertFalse(liquidRefer.paused());
    }

    function test_upgradeTimelock_cannotPauseOrWhitelist() public {
        vm.startPrank(upgradeTimelock);
        vm.expectRevert("Ownable: caller is not the owner");
        liquidRefer.pause();
        vm.expectRevert("Ownable: caller is not the owner");
        liquidRefer.toggleWhiteList(teller, true);
        vm.stopPrank();
    }

    /// @dev Grants `who` each RoleRegistry role whose bit is set in `mask`, optionally skipping UPGRADE_TIMELOCK_ROLE.
    function _grantRoleMask(address who, uint256 mask, bool skipUpgradeTimelock) internal {
        bytes32[9] memory roles = [
            roleRegistry.UPGRADE_TIMELOCK_ROLE(),
            roleRegistry.OPERATION_TIMELOCK_ROLE(),
            roleRegistry.OPERATION_MULTISIG_ROLE(),
            roleRegistry.SUPER_GUARDIAN_ROLE(),
            roleRegistry.GUARDIAN_ROLE(),
            roleRegistry.ORACLE_OPERATIONS_ROLE(),
            roleRegistry.HOUSEKEEPING_OPERATIONS_ROLE(),
            roleRegistry.EXECUTOR_OPERATIONS_ROLE(),
            roleRegistry.EIGENPOD_OPERATIONS_ROLE()
        ];
        vm.startPrank(owner);
        for (uint256 i = skipUpgradeTimelock ? 1 : 0; i < roles.length; i++) {
            if ((mask >> i) & 1 == 1) roleRegistry.grantRole(roles[i], who);
        }
        vm.stopPrank();
    }

    function _assumeFuzzCaller(address caller) internal pure {
        assumeNotZeroAddress(caller);
        assumeNotPrecompile(caller);
        assumeNotForgeAddress(caller);
    }

    /// Pins the upgrade gate: any caller without UPGRADE_TIMELOCK_ROLE reverts, whatever other
    /// roles it holds and whether or not it is the owner.
    function testFuzz_upgrade_onlyUpgradeTimelock(address caller, uint16 roleMask, bool callerIsOwner) public {
        if (callerIsOwner) caller = owner;
        _assumeFuzzCaller(caller);
        vm.assume(caller != upgradeTimelock);
        _grantRoleMask(caller, roleMask, true);
        LiquidRefer newImpl = new LiquidRefer(address(roleRegistry));

        vm.prank(caller);
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        liquidRefer.upgradeTo(address(newImpl));
    }

    /// Pins pause, unpause and the teller whitelist to the owner: a non-owner holding every
    /// RoleRegistry role, the upgrade timelock included, reverts.
    function testFuzz_pauseAndWhitelist_onlyOwner(address caller) public {
        _assumeFuzzCaller(caller);
        vm.assume(caller != owner);
        _grantRoleMask(caller, type(uint256).max, false);

        vm.startPrank(caller);
        vm.expectRevert("Ownable: caller is not the owner");
        liquidRefer.pause();
        vm.expectRevert("Ownable: caller is not the owner");
        liquidRefer.toggleWhiteList(teller, true);
        vm.stopPrank();

        vm.prank(owner);
        liquidRefer.pause();
        vm.prank(caller);
        vm.expectRevert("Ownable: caller is not the owner");
        liquidRefer.unpause();
        assertTrue(liquidRefer.paused());
    }
}

/// @notice Mainnet migration: the live implementation only checks owner, so the operating Safe performs this one
///         upgrade. After it, only the upgrade timelock can upgrade, and state is kept.
///
/// Requires MAINNET_RPC_URL.
contract LiquidReferUpgradeAuthForkTest is Test {
    LiquidRefer internal constant PROXY = LiquidRefer(0x1d536713E681B3679f6201f0aD0f83d79eff3ede);
    address internal constant OPERATING_SAFE = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
    address internal constant UPGRADE_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address internal constant ROLE_REGISTRY = 0x62247D29B4B9BECf4BB73E0c722cf6445cfC7cE9;
    address internal constant LIQUID_ETH_TELLER = 0x9AA79C84b79816ab920bBcE20f8f74557B514734;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"));
    }

    function test_fork_safeMigratesThenOnlyUpgradeTimelockCanUpgrade() public {
        assertEq(PROXY.owner(), OPERATING_SAFE, "live owner");
        bool whitelistedBefore = PROXY.tellerWhiteList(LIQUID_ETH_TELLER);

        LiquidRefer newImpl = new LiquidRefer(ROLE_REGISTRY);
        vm.prank(OPERATING_SAFE);
        PROXY.upgradeTo(address(newImpl));
        assertEq(PROXY.getImplementation(), address(newImpl));
        assertEq(PROXY.owner(), OPERATING_SAFE, "owner kept");
        assertEq(PROXY.tellerWhiteList(LIQUID_ETH_TELLER), whitelistedBefore, "whitelist kept");

        LiquidRefer nextImpl = new LiquidRefer(ROLE_REGISTRY);
        vm.prank(OPERATING_SAFE);
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        PROXY.upgradeTo(address(nextImpl));

        vm.prank(UPGRADE_TIMELOCK);
        PROXY.upgradeTo(address(nextImpl));
        assertEq(PROXY.getImplementation(), address(nextImpl));

        vm.prank(OPERATING_SAFE);
        PROXY.pause();
        assertTrue(PROXY.paused(), "owner still pauses");
    }
}
