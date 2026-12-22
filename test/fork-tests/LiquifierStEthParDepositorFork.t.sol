// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "@etherfi/deposits/Liquifier.sol";

/// @notice Mainnet-fork tests for the stETH par depositor whitelist on the upgraded
///         Liquifier. Deposits real stETH into the live LiquidityPool; Chainlink and
///         Curve `get_dy` are mocked so Curve quotes stETH at a 1% discount.
///
/// Requires MAINNET_RPC_URL.
contract LiquifierStEthParDepositorForkTest is TestSetup {
    address constant CHAINLINK_STETH_ETH_FEED = 0x86392dC19c0b719886221c78AB11eb8Cf5c52812;
    uint256 constant DEPOSIT = 10 ether;
    uint256 constant CURVE_OUT = 9.9 ether; // 0.99 ETH per stETH for DEPOSIT

    address parDepositor = makeAddr("parDepositor");
    address marketDepositor = makeAddr("marketDepositor");

    function setUp() public {
        initializeRealisticFork(MAINNET_FORK);
        setUpLiquifier(MAINNET_FORK);

        vm.prank(owner);
        liquifierInstance.updateQuoteStEthWithCurve(true);
        vm.startPrank(owner);
        liquifierInstance.updateDepositCap(address(stEth), 500_000_000, 2_000_000_000);
        liquifierInstance.setStEthParDepositor(parDepositor, true);
        vm.stopPrank();

        _mockChainlinkAnswer(int256(1 ether), block.timestamp);
        vm.mockCall(
            address(liquifierInstance.stEth_Eth_Pool()),
            abi.encodeWithSelector(ICurvePoolQuoter1.get_dy.selector),
            abi.encode(CURVE_OUT)
        );
    }

    function test_deposit_parVsMarket_onFork() public {
        (uint256 marketDx, uint256 marketReceived) = _deposit(marketDepositor);
        assertEq(marketDx, _discounted(CURVE_OUT < marketReceived ? CURVE_OUT : marketReceived), "market rate");

        (uint256 parDx, uint256 parReceived) = _deposit(parDepositor);
        assertEq(parDx, _discounted(parReceived), "par rate");
        assertGt(parDx, marketDx);

        vm.prank(owner);
        liquifierInstance.setStEthParDepositor(parDepositor, false);
        (uint256 afterDx, uint256 afterReceived) = _deposit(parDepositor);
        assertEq(afterDx, _discounted(CURVE_OUT < afterReceived ? CURVE_OUT : afterReceived), "back to market rate");
    }

    function test_deposit_par_revertsOnStaleFeed_onFork() public {
        _mockChainlinkAnswer(int256(1 ether), block.timestamp - liquifierInstance.stalePriceWindow() - 1);
        _expectDepositRevert(parDepositor, Liquifier.StalePriceFeed.selector);
    }

    function test_deposit_par_revertsOnCurveChainlinkDeviation_onFork() public {
        _mockChainlinkAnswer(int256(1.5 ether), block.timestamp);
        _expectDepositRevert(parDepositor, Liquifier.InvalidStEthPrice.selector);
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    function _discounted(uint256 value) internal view returns (uint256) {
        (,,,, uint16 discount,,,,,,) = liquifierInstance.tokenInfos(address(stEth));
        return (10_000 - uint256(discount)) * value / 10_000;
    }

    /// Returns the eETH amount the Liquifier minted (from `Liquified`) and the stETH it received.
    function _deposit(address depositor) internal returns (uint256 dx, uint256 received) {
        _seedStEth(depositor, DEPOSIT);
        address restaker = liquifierInstance.etherfiRestaker();
        uint256 before = stEth.balanceOf(restaker);

        vm.startPrank(depositor);
        stEth.approve(address(liquifierInstance), DEPOSIT);
        vm.recordLogs();
        liquifierInstance.depositWithERC20(address(stEth), DEPOSIT, 0, address(0));
        vm.stopPrank();

        received = stEth.balanceOf(restaker) - before;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(liquifierInstance) && logs[i].topics[0] == Liquifier.Liquified.selector) {
                (address user, uint256 amount,,) = abi.decode(logs[i].data, (address, uint256, address, bool));
                assertEq(user, depositor);
                dx = amount;
            }
        }
        assertGt(dx, 0, "Liquified emitted");
    }

    function _expectDepositRevert(address depositor, bytes4 selector) internal {
        _seedStEth(depositor, DEPOSIT);
        vm.startPrank(depositor);
        stEth.approve(address(liquifierInstance), DEPOSIT);
        vm.expectRevert(selector);
        liquifierInstance.depositWithERC20(address(stEth), DEPOSIT, 0, address(0));
        vm.stopPrank();
    }

    function _mockChainlinkAnswer(int256 answer, uint256 updatedAt) internal {
        vm.mockCall(
            CHAINLINK_STETH_ETH_FEED,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(0), answer, uint256(0), updatedAt, uint80(0))
        );
    }

    function _seedStEth(address to, uint256 amount) internal {
        vm.deal(to, amount + 1 ether);
        vm.prank(to);
        stEth.submit{value: amount}(address(0));
    }
}
