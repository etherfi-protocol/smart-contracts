// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "../TestSetup.sol";
import "./handlers/SeizeConservationHandler.sol";

/// @notice Stateful invariant suite for eETH / weETH seizeBlacklistedFunds (PR #503).
///         Non-fork: runs on the unit deployment from setUpTests.
///
///         After any sequence of deposits, transfers, wrap / unwrap, rebases, blacklisting
///         (indefinite and the guardian's 3-day timed entry), unblacklisting, time warps,
///         pause toggles and seizures:
///
///         - a seizure never changes eETH.totalShares or weETH.totalSupply;
///         - the seized user ends at a zero balance;
///         - the recipient gains exactly what the user held, which is also the return value;
///         - a blacklisted user's balance is always seizable, paused or not;
///         - a user who is not blacklisted is never seizable;
///         - weETH.totalSupply == sum of tracked weETH balances (plus the setUp baseline);
///         - eETH.totalShares == sum of tracked eETH shares (plus the setUp baseline).
///
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.call-override = false
contract SeizeConservationInvariantTest is TestSetup {
    SeizeConservationHandler internal handler;
    address internal seizeRecipient = makeAddr("seizeConservation.recipient");

    // holdings outside the tracked set at the end of setUp; seizures and the handler's ops
    // never touch these, so they stay constant
    uint256 internal untrackedEEthShares;
    uint256 internal untrackedWeEth;

    function setUp() public {
        setUpTests();

        address[] memory actors = new address[](4);
        for (uint256 i = 0; i < actors.length; i++) {
            actors[i] = address(uint160(uint256(keccak256(abi.encodePacked("seize.actor.", i)))));
            vm.deal(actors[i], 100 ether);
            vm.startPrank(actors[i]);
            liquidityPoolInstance.deposit{value: 20 ether}();
            eETHInstance.approve(address(weEthInstance), type(uint256).max);
            vm.stopPrank();
        }

        address guardian = makeAddr("seizeConservation.guardian");
        address superGuardian = makeAddr("seizeConservation.superGuardian");
        bytes32 guardianRole = roleRegistryInstance.GUARDIAN_ROLE();
        bytes32 superGuardianRole = roleRegistryInstance.SUPER_GUARDIAN_ROLE();
        vm.startPrank(owner);
        roleRegistryInstance.grantRole(guardianRole, guardian);
        roleRegistryInstance.grantRole(superGuardianRole, superGuardian);
        vm.stopPrank();

        // `owner` holds UPGRADE_TIMELOCK_ROLE from setUpTests
        handler = new SeizeConservationHandler(
            liquidityPoolInstance,
            eETHInstance,
            weEthInstance,
            blacklisterInstance,
            owner,
            superGuardian,
            guardian,
            liquidityPoolInstance.etherFiAdminContract(),
            seizeRecipient,
            actors
        );

        untrackedEEthShares = eETHInstance.totalShares() - handler.sumTrackedEEthShares();
        untrackedWeEth = weEthInstance.totalSupply() - handler.sumTrackedWeEth();

        bytes4[] memory selectors = new bytes4[](13);
        selectors[0] = handler.deposit.selector;
        selectors[1] = handler.transferEEth.selector;
        selectors[2] = handler.wrap.selector;
        selectors[3] = handler.unwrap.selector;
        selectors[4] = handler.transferWeEth.selector;
        selectors[5] = handler.rebase.selector;
        selectors[6] = handler.blacklist.selector;
        selectors[7] = handler.blacklistTimed.selector;
        selectors[8] = handler.unblacklist.selector;
        selectors[9] = handler.advanceTime.selector;
        selectors[10] = handler.togglePause.selector;
        selectors[11] = handler.seizeEEth.selector;
        selectors[12] = handler.seizeWeEth.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    // =====================================================================
    // Per-seizure properties (checked in the handler, surfaced as ghosts)
    // =====================================================================

    function invariant_seize_conserves_supply() public view {
        assertFalse(handler.ghost_eEthSeizeChangedTotalShares(), "eETH seize changed totalShares");
        assertFalse(handler.ghost_weEthSeizeChangedSupply(), "weETH seize changed totalSupply");
        assertFalse(handler.ghost_weEthSeizeChangedEEthTotalShares(), "weETH seize changed eETH totalShares");
    }

    function invariant_seize_zeroes_user_and_pays_recipient_exactly() public view {
        assertFalse(handler.ghost_seizedUserNotZeroed(), "seized user balance not zero");
        assertFalse(handler.ghost_recipientGainMismatch(), "recipient gain != seized user's prior balance");
        assertFalse(handler.ghost_returnValueMismatch(), "seize return value != amount moved");
    }

    function invariant_seize_gated_on_blacklist_only() public view {
        assertFalse(handler.ghost_blacklistedSeizeReverted(), "seizing a blacklisted user reverted");
        assertFalse(handler.ghost_nonBlacklistedSeizeSucceeded(), "seized a user who was not blacklisted");
    }

    // =====================================================================
    // Balance-sum conservation
    // =====================================================================

    function invariant_weEth_supply_equals_tracked_balances() public view {
        assertEq(weEthInstance.totalSupply(), handler.sumTrackedWeEth() + untrackedWeEth, "weETH supply != sum of balances");
    }

    function invariant_eEth_totalShares_equals_tracked_shares() public view {
        assertEq(eETHInstance.totalShares(), handler.sumTrackedEEthShares() + untrackedEEthShares, "eETH totalShares != sum of shares");
    }

    function invariant_weEth_fully_backed() public view {
        assertGe(eETHInstance.shares(address(weEthInstance)), weEthInstance.totalSupply(), "weETH supply exceeds eETH shares held");
    }

    // =====================================================================
    // Coverage summary
    // =====================================================================

    function invariant_call_coverage_summary() public {
        emit log_named_uint("deposit                   ", handler.callCounts("deposit"));
        emit log_named_uint("wrap                      ", handler.callCounts("wrap"));
        emit log_named_uint("unwrap                    ", handler.callCounts("unwrap"));
        emit log_named_uint("transferEEth              ", handler.callCounts("transferEEth"));
        emit log_named_uint("transferWeEth             ", handler.callCounts("transferWeEth"));
        emit log_named_uint("rebase                    ", handler.callCounts("rebase"));
        emit log_named_uint("blacklist                 ", handler.callCounts("blacklist"));
        emit log_named_uint("blacklistTimed            ", handler.callCounts("blacklistTimed"));
        emit log_named_uint("unblacklist               ", handler.callCounts("unblacklist"));
        emit log_named_uint("pause                     ", handler.callCounts("pause"));
        emit log_named_uint("seize_while_paused        ", handler.callCounts("seize_while_paused"));
        emit log_named_uint("seizeEEth                 ", handler.callCounts("seizeEEth"));
        emit log_named_uint("seizeEEth_unlisted_revert ", handler.callCounts("seizeEEth_unlisted_revert"));
        emit log_named_uint("seizeWeEth                ", handler.callCounts("seizeWeEth"));
        emit log_named_uint("seizeWeEth_unlisted_revert", handler.callCounts("seizeWeEth_unlisted_revert"));
    }
}
