// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";

/// @notice Mainnet-fork tests for requestWithdrawBatch splitting amounts above maxWithdrawAmount (STAKE-2477,
///         SEC-1659). Runs the upgraded LiquidityPool against live eETH, weETH and WithdrawRequestNFT state, and
///         shows the live WeETHWithdrawAdapter keeps working against it because requestWithdraw still returns
///         a single uint256.
///
/// Requires MAINNET_RPC_URL.
contract SplitWithdrawRequestForkTest is TestSetup {
    /// @dev WeETHWithdrawAdapter implementation live on mainnet before this upgrade (ERC1967 slot read 2026-12-17)
    address constant LIVE_ADAPTER_IMPL = 0xbe386B1Fb51ffAcAE0522a5dA099371cd4a2AAeA;

    address user = makeAddr("splitUser");

    function setUp() public {
        initializeRealisticFork(MAINNET_FORK);
    }

    function _fundEEth(uint256 amount) internal {
        vm.deal(user, amount + 1 ether);
        vm.prank(user);
        liquidityPoolInstance.deposit{value: amount + 1 ether}();
    }

    /// @dev TestSetup upgrades the adapter with the pool; this rolls it back to the live implementation
    function _rollBackAdapterToLive() internal {
        address upgrader = makeAddr("upgradeTimelock");
        bytes32 role = roleRegistryInstance.UPGRADE_TIMELOCK_ROLE();
        address rrOwner = roleRegistryInstance.owner();
        vm.prank(rrOwner);
        roleRegistryInstance.grantRole(role, upgrader);
        vm.prank(upgrader);
        WeETHWithdrawAdapter(address(weEthWithdrawAdapterInstance)).upgradeTo(LIVE_ADAPTER_IMPL);
    }

    function test_fork_eEth_batch_aboveMax_splitsAgainstLiveState() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 amount = 2 * max + 500 ether;
        _fundEEth(amount);

        uint256 nftEEthBefore = eETHInstance.balanceOf(address(withdrawRequestNFTInstance));
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();

        vm.startPrank(user);
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        uint256[] memory ids = liquidityPoolInstance.requestWithdrawBatch(user, amount);
        vm.stopPrank();

        assertEq(ids.length, 3, "chunk count");
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(ids[i], nextIdBefore + i, "ids continue the live sequence");
            assertEq(withdrawRequestNFTInstance.ownerOf(ids[i]), user, "recipient owns each request");
            total += withdrawRequestNFTInstance.getRequest(ids[i]).amountOfEEth;
        }
        assertEq(withdrawRequestNFTInstance.getRequest(ids[0]).amountOfEEth, max);
        assertEq(withdrawRequestNFTInstance.getRequest(ids[2]).amountOfEEth, 500 ether);
        assertEq(total, amount, "chunks sum to the request");
        assertApproxEqAbs(
            eETHInstance.balanceOf(address(withdrawRequestNFTInstance)) - nftEEthBefore, amount, 3, "eETH escrowed"
        );
    }

    function test_fork_eEth_batch_belowMinRemainder_toppedUp() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 min = liquidityPoolInstance.minWithdrawAmount();
        uint256 amount = max + min / 100;
        _fundEEth(amount);

        vm.startPrank(user);
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        uint256[] memory ids = liquidityPoolInstance.requestWithdrawBatch(user, amount);
        vm.stopPrank();

        assertEq(ids.length, 2, "chunk count");
        assertEq(withdrawRequestNFTInstance.getRequest(ids[0]).amountOfEEth, amount - min);
        assertEq(withdrawRequestNFTInstance.getRequest(ids[1]).amountOfEEth, min);
    }

    function test_fork_eEth_requestWithdraw_aboveMax_reverts() public {
        uint256 amount = liquidityPoolInstance.maxWithdrawAmount() + 1 ether;
        _fundEEth(amount);

        vm.startPrank(user);
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(user, amount);
        vm.stopPrank();
    }

    /// @dev The upgraded pool keeps requestWithdraw's uint256 return, so the live adapter still returns
    ///      the real request id when it is not upgraded in the same batch.
    function test_fork_liveAdapter_requestWithdraw_returnsRequestId() public {
        _rollBackAdapterToLive();
        uint256 amount = 10 ether;
        _fundEEth(amount);
        vm.startPrank(user);
        eETHInstance.approve(address(weEthInstance), amount);
        uint256 weEthAmount = weEthInstance.wrap(amount);
        IERC20(address(weEthInstance)).approve(address(weEthWithdrawAdapterInstance), weEthAmount);
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();
        uint256 requestId = weEthWithdrawAdapterInstance.requestWithdraw(weEthAmount, user);
        vm.stopPrank();

        assertEq(requestId, nextIdBefore, "live adapter returns the real request id");
        assertEq(withdrawRequestNFTInstance.ownerOf(requestId), user, "recipient owns the request");
        assertApproxEqAbs(
            withdrawRequestNFTInstance.getRequest(requestId).amountOfEEth, amount, 2, "request holds the unwrapped eETH"
        );
    }

    function test_fork_upgradedAdapter_weEth_batch_aboveMax_splits() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 eEthIn = 2 * max + 250 ether;
        _fundEEth(eEthIn);

        vm.startPrank(user);
        eETHInstance.approve(address(weEthInstance), eEthIn);
        uint256 weEthAmount = weEthInstance.wrap(eEthIn);
        IERC20(address(weEthInstance)).approve(address(weEthWithdrawAdapterInstance), weEthAmount);
        uint256 expectedEEth = weEthInstance.getEETHByWeETH(weEthAmount);
        uint256[] memory ids = weEthWithdrawAdapterInstance.requestWithdrawBatch(weEthAmount, user);
        vm.stopPrank();

        assertEq(ids.length, 3, "chunk count");
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(withdrawRequestNFTInstance.ownerOf(ids[i]), user, "recipient owns each request");
            total += withdrawRequestNFTInstance.getRequest(ids[i]).amountOfEEth;
        }
        assertEq(withdrawRequestNFTInstance.getRequest(ids[0]).amountOfEEth, max);
        assertApproxEqAbs(total, expectedEEth, 2, "chunks sum to the unwrapped eETH");
    }
}
