// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "@tests/TestSetup.sol";
import "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";
import "@etherfi/governance/utils/Pausable.sol";
import "@etherfi/governance/utils/PausableUntil.sol";

/// @notice Pins the pause gates on every Pausable / PausableUntil contract in the local deployment,
///         with fuzzed callers that hold an exact set of roles.
///
///         pause(), unpause() and unpauseUntil() need SUPER_GUARDIAN_ROLE. pauseUntil() needs
///         GUARDIAN_ROLE, except on eETH and weETH where it needs SUPER_GUARDIAN_ROLE.
///
///         Not covered here:
///         - MembershipManager (archive): only Pausable after _upgradeMembershipManagerFromV0ToV1,
///           and retired.
///         - LiquidRefer: OpenZeppelin PausableUpgradeable gated by the owner, not the role
///           registry; covered in test/liquid-tests/LiquidReferUpgradeAuth.t.sol.
contract PausableGatesTest is TestSetup {
    WeETHWithdrawAdapter internal weEthWithdrawAdapter;

    bytes32 internal superGuardianRole;
    bytes32 internal guardianRole;

    function setUp() public {
        setUpTests();

        // TestSetup only wires the adapter up in fork mode, so deploy it here
        WeETHWithdrawAdapter impl = new WeETHWithdrawAdapter(
            address(weEthInstance),
            address(eETHInstance),
            address(liquidityPoolInstance),
            address(roleRegistryInstance),
            address(blacklisterInstance)
        );
        weEthWithdrawAdapter = WeETHWithdrawAdapter(address(new UUPSProxy(address(impl), "")));
        weEthWithdrawAdapter.initialize();

        superGuardianRole = roleRegistryInstance.SUPER_GUARDIAN_ROLE();
        guardianRole = roleRegistryInstance.GUARDIAN_ROLE();
    }

    /// @dev Contracts whose pauseUntil() is gated by GUARDIAN_ROLE.
    function _guardianPauseUntilTargets() internal view returns (address[] memory targets) {
        targets = new address[](11);
        targets[0] = address(liquidityPoolInstance);
        targets[1] = address(liquifierInstance);
        targets[2] = address(etherFiRestakerInstance);
        targets[3] = address(cumulativeMerkleRewardsDistributorInstance);
        targets[4] = address(withdrawRequestNFTInstance);
        targets[5] = address(etherFiRedemptionManagerInstance);
        targets[6] = address(priorityQueueInstance);
        targets[7] = address(weEthWithdrawAdapter);
        targets[8] = address(auctionInstance);
        targets[9] = address(managerInstance);
        targets[10] = address(etherFiOracleInstance);
    }

    /// @dev Contracts whose pauseUntil() is gated by SUPER_GUARDIAN_ROLE.
    function _superGuardianPauseUntilTargets() internal view returns (address[] memory targets) {
        targets = new address[](2);
        targets[0] = address(eETHInstance);
        targets[1] = address(weEthInstance);
    }

    /// @dev Every Pausable contract: the PausableUntil ones plus the plain Pausable ones.
    function _pausableTargets() internal view returns (address[] memory targets) {
        address[] memory guardianTargets = _guardianPauseUntilTargets();
        address[] memory superGuardianTargets = _superGuardianPauseUntilTargets();
        targets = new address[](guardianTargets.length + superGuardianTargets.length + 2);
        uint256 n;
        for (uint256 i = 0; i < guardianTargets.length; i++) targets[n++] = guardianTargets[i];
        for (uint256 i = 0; i < superGuardianTargets.length; i++) targets[n++] = superGuardianTargets[i];
        targets[n++] = address(rateLimiterInstance);
        targets[n++] = address(nodeOperatorManagerInstance);
    }

    function _superGuardianOnly() internal returns (address superGuardian) {
        superGuardian = makeAddr("superGuardianOnly");
        _grantSingleRole(superGuardian, superGuardianRole);
    }

    function _guardianOnly() internal returns (address guardian) {
        guardian = makeAddr("guardianOnly");
        _grantSingleRole(guardian, guardianRole);
    }

    /// A caller with every role except SUPER_GUARDIAN_ROLE cannot pause, unpause or lift a timed
    /// pause on any contract; a SUPER_GUARDIAN_ROLE-only holder can do all three.
    function testFuzz_pausable_superGuardianOnly(address caller) public {
        _assumeRoleless(caller);
        _grantAllRolesExcept(caller, superGuardianRole);
        address superGuardian = _superGuardianOnly();

        address[] memory targets = _pausableTargets();
        for (uint256 i = 0; i < targets.length; i++) {
            Pausable target = Pausable(targets[i]);
            if (target.paused()) {
                vm.prank(superGuardian);
                target.unpause();
            }

            vm.prank(caller);
            vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
            target.pause();

            vm.prank(superGuardian);
            target.pause();
            assertTrue(target.paused(), "super guardian pauses");

            vm.prank(caller);
            vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
            target.unpause();

            vm.prank(superGuardian);
            target.unpause();
            assertFalse(target.paused(), "super guardian unpauses");
        }

        // The caller holds GUARDIAN_ROLE, so it can start a timed pause on the guardian-gated
        // contracts but never lift one.
        address[] memory guardianTargets = _guardianPauseUntilTargets();
        for (uint256 i = 0; i < guardianTargets.length; i++) {
            PausableUntil target = PausableUntil(guardianTargets[i]);
            vm.prank(caller);
            target.pauseUntil();
            assertGe(target.pausedUntil(), block.timestamp);
            _assertOnlySuperGuardianLiftsTimedPause(target, caller, superGuardian);
        }

        address[] memory superGuardianTargets = _superGuardianPauseUntilTargets();
        for (uint256 i = 0; i < superGuardianTargets.length; i++) {
            PausableUntil target = PausableUntil(superGuardianTargets[i]);
            vm.prank(caller);
            vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
            target.pauseUntil();

            vm.prank(superGuardian);
            target.pauseUntil();
            assertGe(target.pausedUntil(), block.timestamp);
            _assertOnlySuperGuardianLiftsTimedPause(target, caller, superGuardian);
        }
    }

    /// A caller with every role except GUARDIAN_ROLE (so including SUPER_GUARDIAN_ROLE) cannot
    /// start a timed pause on the guardian-gated contracts, but can on eETH and weETH. A
    /// GUARDIAN_ROLE-only holder is the mirror image.
    function testFuzz_pausable_pauseUntil_guardianGate(address caller) public {
        _assumeRoleless(caller);
        _grantAllRolesExcept(caller, guardianRole);
        address guardian = _guardianOnly();

        address[] memory guardianTargets = _guardianPauseUntilTargets();
        for (uint256 i = 0; i < guardianTargets.length; i++) {
            PausableUntil target = PausableUntil(guardianTargets[i]);
            vm.prank(caller);
            vm.expectRevert(RoleRegistry.OnlyGuardian.selector);
            target.pauseUntil();

            vm.prank(guardian);
            target.pauseUntil();
            assertGe(target.pausedUntil(), block.timestamp);
        }

        address[] memory superGuardianTargets = _superGuardianPauseUntilTargets();
        for (uint256 i = 0; i < superGuardianTargets.length; i++) {
            PausableUntil target = PausableUntil(superGuardianTargets[i]);
            vm.prank(guardian);
            vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
            target.pauseUntil();

            vm.prank(caller);
            target.pauseUntil();
            assertGe(target.pausedUntil(), block.timestamp);
        }
    }

    function _assertOnlySuperGuardianLiftsTimedPause(PausableUntil target, address caller, address superGuardian) internal {
        vm.prank(caller);
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        target.unpauseUntil();

        vm.prank(superGuardian);
        target.unpauseUntil();
        assertEq(target.pausedUntil(), 0, "super guardian lifts the timed pause");
    }
}
