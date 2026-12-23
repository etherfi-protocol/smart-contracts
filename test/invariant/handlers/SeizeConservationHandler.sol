// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/StdUtils.sol";
import "forge-std/Vm.sol";

import "@etherfi/core/LiquidityPool.sol";
import "@etherfi/core/EETH.sol";
import "@etherfi/core/WeETH.sol";
import "@etherfi/governance/Blacklister.sol";

/// @notice Stateful-invariant handler for eETH / weETH seizeBlacklistedFunds.
///
///         Drives deposits, eETH and weETH transfers, wrap / unwrap, positive rebases,
///         indefinite and timed (guardian, 3-day) blacklisting, unblacklisting, time warps,
///         pause toggles, and seizures of both tokens. Each seizure is checked in place and
///         any violation sets a ghost flag that the invariant file asserts never trips:
///
///         - eETH seize leaves eETH.totalShares unchanged.
///         - weETH seize leaves weETH.totalSupply and eETH.totalShares unchanged.
///         - the seized user's balance (eETH shares / weETH) is 0 afterwards.
///         - the recipient gains exactly the user's prior balance, and exactly the
///           returned amount (shares for eETH, weETH for weETH).
///         - a seizure of a currently blacklisted user to the (never blacklisted)
///           recipient never reverts, paused or not.
///         - a seizure of a user who is not blacklisted (never listed, unblacklisted,
///           or timed blacklist expired) always reverts and moves nothing.
///
///         Every address the handler can move eETH shares or weETH to is tracked (the actors,
///         the seize recipient and, for eETH shares, the weETH contract). Rebases pass zero
///         protocol fees, so no fee shares are minted elsewhere. The invariant file uses these
///         sums to check balance conservation against totalShares / totalSupply.
contract SeizeConservationHandler is StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    LiquidityPool public immutable lp;
    EETH public immutable eETH;
    WeETH public immutable weETH;
    Blacklister public immutable blacklister;
    address public immutable upgradeTimelock;   // holds UPGRADE_TIMELOCK_ROLE
    address public immutable superGuardian;     // blacklistUser / unblacklistUser / pause / unpause
    address public immutable guardian;          // blacklistUserUntil (timed)
    address public immutable etherFiAdminContract;
    address public immutable recipient;         // never blacklisted

    address[] public actors;

    // ---- ghost flags ----
    bool public ghost_eEthSeizeChangedTotalShares;
    bool public ghost_weEthSeizeChangedSupply;
    bool public ghost_weEthSeizeChangedEEthTotalShares;
    bool public ghost_seizedUserNotZeroed;
    bool public ghost_recipientGainMismatch;
    bool public ghost_returnValueMismatch;
    bool public ghost_blacklistedSeizeReverted;
    bool public ghost_nonBlacklistedSeizeSucceeded;

    mapping(bytes32 => uint256) public callCounts;

    constructor(
        LiquidityPool _lp,
        EETH _eETH,
        WeETH _weETH,
        Blacklister _blacklister,
        address _upgradeTimelock,
        address _superGuardian,
        address _guardian,
        address _etherFiAdminContract,
        address _recipient,
        address[] memory _actors
    ) {
        lp = _lp;
        eETH = _eETH;
        weETH = _weETH;
        blacklister = _blacklister;
        upgradeTimelock = _upgradeTimelock;
        superGuardian = _superGuardian;
        guardian = _guardian;
        etherFiAdminContract = _etherFiAdminContract;
        recipient = _recipient;
        for (uint256 i = 0; i < _actors.length; i++) actors.push(_actors[i]);
    }

    // =====================================================================
    // Balance-moving ops
    // =====================================================================

    function deposit(uint256 actorSeed, uint96 amount) external {
        address actor = _actor(actorSeed);
        uint256 amt = bound(uint256(amount), 0.01 ether, 50 ether);
        vm.deal(actor, actor.balance + amt);
        vm.prank(actor);
        try lp.deposit{value: amt}() { callCounts["deposit"]++; } catch { callCounts["deposit_revert"]++; }
    }

    function transferEEth(uint256 fromSeed, uint256 toSeed, uint96 amount) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        uint256 bal = eETH.balanceOf(from);
        if (bal == 0) { callCounts["transferEEth_skipped"]++; return; }
        uint256 amt = bound(uint256(amount), 1, bal);
        vm.prank(from);
        try eETH.transfer(to, amt) { callCounts["transferEEth"]++; } catch { callCounts["transferEEth_revert"]++; }
    }

    function wrap(uint256 actorSeed, uint96 amount) external {
        address actor = _actor(actorSeed);
        uint256 bal = eETH.balanceOf(actor);
        if (bal < 1 gwei) { callCounts["wrap_skipped"]++; return; }
        uint256 amt = bound(uint256(amount), 1 gwei, bal);
        vm.prank(actor);
        try weETH.wrap(amt) { callCounts["wrap"]++; } catch { callCounts["wrap_revert"]++; }
    }

    function unwrap(uint256 actorSeed, uint96 amount) external {
        address actor = _actor(actorSeed);
        uint256 bal = weETH.balanceOf(actor);
        if (bal == 0) { callCounts["unwrap_skipped"]++; return; }
        uint256 amt = bound(uint256(amount), 1, bal);
        vm.prank(actor);
        try weETH.unwrap(amt) { callCounts["unwrap"]++; } catch { callCounts["unwrap_revert"]++; }
    }

    function transferWeEth(uint256 fromSeed, uint256 toSeed, uint96 amount) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        uint256 bal = weETH.balanceOf(from);
        if (bal == 0) { callCounts["transferWeEth_skipped"]++; return; }
        uint256 amt = bound(uint256(amount), 1, bal);
        vm.prank(from);
        try weETH.transfer(to, amt) { callCounts["transferWeEth"]++; } catch { callCounts["transferWeEth_revert"]++; }
    }

    function rebase(uint96 amount) external {
        uint256 maxIncrease = (lp.getTotalPooledEther() * lp.MAX_POSITIVE_REBASE_BPS()) / 10_000;
        if (maxIncrease == 0) { callCounts["rebase_skipped"]++; return; }
        uint256 amt = bound(uint256(amount), 1, maxIncrease);
        vm.prank(etherFiAdminContract);
        try lp.rebase(int128(uint128(amt)), 0) { callCounts["rebase"]++; } catch { callCounts["rebase_revert"]++; }
    }

    // =====================================================================
    // Blacklist / pause / time
    // =====================================================================

    function blacklist(uint256 actorSeed) external {
        vm.prank(superGuardian);
        blacklister.blacklistUser(_actor(actorSeed));
        callCounts["blacklist"]++;
    }

    function blacklistTimed(uint256 actorSeed) external {
        vm.prank(guardian);
        try blacklister.blacklistUserUntil(_actor(actorSeed)) { callCounts["blacklistTimed"]++; }
        catch { callCounts["blacklistTimed_revert"]++; }
    }

    function unblacklist(uint256 actorSeed) external {
        vm.prank(superGuardian);
        blacklister.unblacklistUser(_actor(actorSeed));
        callCounts["unblacklist"]++;
    }

    function advanceTime(uint32 secs) external {
        vm.warp(block.timestamp + bound(uint256(secs), 1, 4 days));
        callCounts["advanceTime"]++;
    }

    function togglePause(bool weEthToken) external {
        Pausable token = weEthToken ? Pausable(address(weETH)) : Pausable(address(eETH));
        bool isPaused = token.paused(); // read before the prank, which the next external call consumes
        vm.prank(superGuardian);
        if (isPaused) {
            try token.unpause() { callCounts["unpause"]++; } catch { callCounts["unpause_revert"]++; }
        } else {
            try token.pause() { callCounts["pause"]++; } catch { callCounts["pause_revert"]++; }
        }
    }

    // =====================================================================
    // Seizures
    // =====================================================================

    function seizeEEth(uint256 actorSeed) external {
        address user = _actor(actorSeed);
        bool listed = blacklister.isBlacklisted(user);
        uint256 totalSharesBefore = eETH.totalShares();
        uint256 userShares = eETH.shares(user);
        uint256 recipientShares = eETH.shares(recipient);

        vm.prank(upgradeTimelock);
        try eETH.seizeBlacklistedFunds(user, recipient) returns (uint256 seized) {
            if (!listed) ghost_nonBlacklistedSeizeSucceeded = true;
            if (eETH.totalShares() != totalSharesBefore) ghost_eEthSeizeChangedTotalShares = true;
            if (eETH.shares(user) != 0) ghost_seizedUserNotZeroed = true;
            if (eETH.shares(recipient) != recipientShares + userShares) ghost_recipientGainMismatch = true;
            if (seized != userShares) ghost_returnValueMismatch = true;
            callCounts[listed ? bytes32("seizeEEth") : bytes32("seizeEEth_unlisted_ok")]++;
            if (eETH.paused()) callCounts["seize_while_paused"]++;
        } catch {
            if (listed) ghost_blacklistedSeizeReverted = true;
            if (eETH.shares(user) != userShares || eETH.shares(recipient) != recipientShares) {
                ghost_nonBlacklistedSeizeSucceeded = true;
            }
            callCounts[listed ? bytes32("seizeEEth_listed_revert") : bytes32("seizeEEth_unlisted_revert")]++;
        }
    }

    function seizeWeEth(uint256 actorSeed) external {
        address user = _actor(actorSeed);
        bool listed = blacklister.isBlacklisted(user);
        uint256 supplyBefore = weETH.totalSupply();
        uint256 eEthTotalSharesBefore = eETH.totalShares();
        uint256 userBal = weETH.balanceOf(user);
        uint256 recipientBal = weETH.balanceOf(recipient);

        vm.prank(upgradeTimelock);
        try weETH.seizeBlacklistedFunds(user, recipient) returns (uint256 seized) {
            if (!listed) ghost_nonBlacklistedSeizeSucceeded = true;
            if (weETH.totalSupply() != supplyBefore) ghost_weEthSeizeChangedSupply = true;
            if (eETH.totalShares() != eEthTotalSharesBefore) ghost_weEthSeizeChangedEEthTotalShares = true;
            if (weETH.balanceOf(user) != 0) ghost_seizedUserNotZeroed = true;
            if (weETH.balanceOf(recipient) != recipientBal + userBal) ghost_recipientGainMismatch = true;
            if (seized != userBal) ghost_returnValueMismatch = true;
            callCounts[listed ? bytes32("seizeWeEth") : bytes32("seizeWeEth_unlisted_ok")]++;
            if (weETH.paused()) callCounts["seize_while_paused"]++;
        } catch {
            if (listed) ghost_blacklistedSeizeReverted = true;
            callCounts[listed ? bytes32("seizeWeEth_listed_revert") : bytes32("seizeWeEth_unlisted_revert")]++;
        }
    }

    // =====================================================================
    // Read helpers
    // =====================================================================

    function actorsLength() external view returns (uint256) { return actors.length; }

    /// @notice Sum of weETH over every address that can hold it in this harness.
    function sumTrackedWeEth() external view returns (uint256 acc) {
        for (uint256 i = 0; i < actors.length; i++) acc += weETH.balanceOf(actors[i]);
        acc += weETH.balanceOf(recipient);
    }

    /// @notice Sum of eETH shares over every address the handler can move shares to.
    function sumTrackedEEthShares() external view returns (uint256 acc) {
        for (uint256 i = 0; i < actors.length; i++) acc += eETH.shares(actors[i]);
        acc += eETH.shares(recipient);
        acc += eETH.shares(address(weETH));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }
}
