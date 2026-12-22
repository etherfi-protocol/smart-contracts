// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";

/// @notice Mainnet-fork tests for requestWithdraw splitting amounts above maxWithdrawAmount (STAKE-2477).
///         Runs the upgraded LiquidityPool against live eETH, weETH and WithdrawRequestNFT state, and shows
///         why WeETHWithdrawAdapter must be upgraded in the same batch as the pool.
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

    function test_fork_eEth_aboveMax_splitsAgainstLiveState() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 amount = 2 * max + 500 ether;
        _fundEEth(amount);

        uint256 nftEEthBefore = eETHInstance.balanceOf(address(withdrawRequestNFTInstance));
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();

        vm.startPrank(user);
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        uint256[] memory ids = liquidityPoolInstance.requestWithdraw(user, amount);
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

    function test_fork_eEth_belowMinRemainder_toppedUp() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 min = liquidityPoolInstance.minWithdrawAmount();
        uint256 amount = max + min / 100;
        _fundEEth(amount);

        vm.startPrank(user);
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        uint256[] memory ids = liquidityPoolInstance.requestWithdraw(user, amount);
        vm.stopPrank();

        assertEq(ids.length, 2, "chunk count");
        assertEq(withdrawRequestNFTInstance.getRequest(ids[0]).amountOfEEth, amount - min);
        assertEq(withdrawRequestNFTInstance.getRequest(ids[1]).amountOfEEth, min);
    }

    /// @dev Upgrading the pool without the adapter breaks weETH withdrawals: the live adapter decodes the
    ///      pool's uint256[] return as a single uint256 and hands the caller the array offset (32) as its id.
    function test_fork_liveAdapter_misreadsArrayReturn() public {
        _rollBackAdapterToLive();
        uint256 amount = 10 ether;
        _fundEEth(amount);
        vm.startPrank(user);
        eETHInstance.approve(address(weEthInstance), amount);
        uint256 weEthAmount = weEthInstance.wrap(amount);
        IERC20(address(weEthInstance)).approve(address(weEthWithdrawAdapterInstance), weEthAmount);
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();
        (bool ok, bytes memory ret) = address(weEthWithdrawAdapterInstance).call(
            abi.encodeWithSignature("requestWithdraw(uint256,address)", weEthAmount, user)
        );
        vm.stopPrank();

        assertTrue(ok, "live adapter call succeeds");
        assertEq(abi.decode(ret, (uint256)), 32, "returns the array offset, not the request id");
        assertTrue(nextIdBefore != 32, "the real id differs");
        assertEq(withdrawRequestNFTInstance.ownerOf(nextIdBefore), user, "the request itself was created");
    }

    function test_fork_upgradedAdapter_weEth_aboveMax_splits() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 eEthIn = 2 * max + 250 ether;
        _fundEEth(eEthIn);

        vm.startPrank(user);
        eETHInstance.approve(address(weEthInstance), eEthIn);
        uint256 weEthAmount = weEthInstance.wrap(eEthIn);
        IERC20(address(weEthInstance)).approve(address(weEthWithdrawAdapterInstance), weEthAmount);
        uint256 expectedEEth = weEthInstance.getEETHByWeETH(weEthAmount);
        uint256[] memory ids = weEthWithdrawAdapterInstance.requestWithdraw(weEthAmount, user);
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
