// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import "@etherfi/deposits/Liquifier.sol";
import "@etherfi/governance/RoleRegistry.sol";
import "@etherfi/utils/UUPSProxy.sol";
import "@tests/mocks/MockChainlinkPriceFeed.sol";

contract ParMockCurvePool {
    uint256 public rate; // ETH out per 1e18 stETH in

    function set(uint256 _rate) external {
        rate = _rate;
    }

    function get_dy(int128, int128, uint256 dx) external view returns (uint256) {
        return dx * rate / 1e18;
    }
}

contract ParMockStEth is ERC20 {
    constructor() ERC20("Mock stETH", "stETH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Records the amount the Liquifier asks it to mint so tests can read the minted value.
contract ParMockLiquidityPool {
    uint256 public lastAmount;
    address public lastRecipient;

    function depositToRecipient(address _recipient, uint256 _amount, address) external returns (uint256) {
        lastRecipient = _recipient;
        lastAmount = _amount;
        return _amount;
    }
}

contract ParMockBlacklister {
    function nonBlacklisted(address) external view {}
}

/// @notice Tests for the stETH par depositor whitelist on `Liquifier`.
///         Runs without a fork: mock stETH, Curve, Chainlink feed, liquidity pool and blacklister.
contract LiquifierStEthParDepositorTest is Test {
    Liquifier internal liquifier;
    RoleRegistry internal roleRegistry;
    MockChainlinkPriceFeed internal feed;
    ParMockCurvePool internal curve;
    ParMockStEth internal stEth;
    ParMockLiquidityPool internal pool;

    address internal owner = address(0xA11CE);
    address internal timelock = makeAddr("operatingTimelock");
    address internal multisig = makeAddr("operatingMultisig");
    address internal parDepositor = makeAddr("parDepositor");
    address internal marketDepositor = makeAddr("marketDepositor");

    uint256 internal constant STALE_WINDOW = 1 days;
    uint256 internal constant MAX_DEVIATION_BPS = 500;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant MAX_PRICE_THRESHOLD = 1e16;
    uint16 internal constant DISCOUNT_BPS = 50;
    uint256 internal constant CURVE_RATE = 0.99 ether;

    event StEthParDepositorUpdated(address indexed account, bool isPar);

    function setUp() public {
        vm.warp(1_700_000_000);

        RoleRegistry rrImpl = new RoleRegistry(address(0xdead));
        UUPSProxy rrProxy = new UUPSProxy(address(rrImpl), abi.encodeWithSelector(RoleRegistry.initialize.selector, owner));
        roleRegistry = RoleRegistry(address(rrProxy));

        feed = new MockChainlinkPriceFeed(int256(1 ether), block.timestamp);
        curve = new ParMockCurvePool();
        curve.set(CURVE_RATE);
        stEth = new ParMockStEth();
        pool = new ParMockLiquidityPool();

        ILiquifier.ConstructorAddresses memory addrs = ILiquifier.ConstructorAddresses({
            liquidityPool: address(pool),
            lidoWithdrawalQueue: address(0xA2),
            lido: address(stEth),
            stEth_Eth_Pool: address(curve),
            roleRegistry: address(roleRegistry),
            stEthPriceFeed: address(feed),
            blacklister: address(new ParMockBlacklister()),
            etherfiRestaker: address(0xA5),
            l1SyncPool: address(0xA6)
        });
        Liquifier impl = new Liquifier(addrs, 0, STALE_WINDOW, MAX_DEVIATION_BPS, MAX_PRICE_THRESHOLD);
        liquifier = Liquifier(payable(address(new UUPSProxy(address(impl), ""))));
        liquifier.initialize(uint32(1 hours));

        bytes32 timelockRole = roleRegistry.OPERATION_TIMELOCK_ROLE();
        bytes32 multisigRole = roleRegistry.OPERATION_MULTISIG_ROLE();
        bytes32 upgradeRole = roleRegistry.UPGRADE_TIMELOCK_ROLE();
        vm.startPrank(owner);
        roleRegistry.grantRole(timelockRole, timelock);
        roleRegistry.grantRole(multisigRole, multisig);
        roleRegistry.grantRole(upgradeRole, owner);
        vm.stopPrank();

        vm.prank(owner);
        liquifier.updateWhitelistedToken(address(stEth), true);
        vm.startPrank(timelock);
        liquifier.updateDepositCap(address(stEth), 100_000, 1_000_000);
        liquifier.updateDiscountInBasisPoints(address(stEth), DISCOUNT_BPS);
        vm.stopPrank();
        vm.prank(multisig);
        liquifier.updateQuoteStEthWithCurve(true);

        vm.prank(multisig);
        liquifier.setStEthParDepositor(parDepositor, true);
    }

    // -----------------------------------------------------------------------
    // Gating
    // -----------------------------------------------------------------------

    function test_add_byMultisig_succeeds() public {
        address account = makeAddr("newPar");
        vm.expectEmit(true, false, false, true, address(liquifier));
        emit StEthParDepositorUpdated(account, true);
        vm.prank(multisig);
        liquifier.setStEthParDepositor(account, true);
        assertTrue(liquifier.stEthParDepositors(account));
    }

    function test_add_byTimelock_reverts() public {
        vm.prank(timelock);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        liquifier.setStEthParDepositor(makeAddr("newPar"), true);
    }

    function test_remove_byMultisig_succeeds() public {
        vm.expectEmit(true, false, false, true, address(liquifier));
        emit StEthParDepositorUpdated(parDepositor, false);
        vm.prank(multisig);
        liquifier.setStEthParDepositor(parDepositor, false);
        assertFalse(liquifier.stEthParDepositors(parDepositor));
    }

    function test_remove_byTimelock_reverts() public {
        vm.prank(timelock);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        liquifier.setStEthParDepositor(parDepositor, false);
    }

    function test_set_byUnauthorized_reverts() public {
        vm.prank(marketDepositor);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        liquifier.setStEthParDepositor(marketDepositor, true);

        vm.prank(marketDepositor);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        liquifier.setStEthParDepositor(parDepositor, false);
    }

    function test_set_zeroAddress_reverts() public {
        vm.prank(multisig);
        vm.expectRevert(Liquifier.AddressZero.selector);
        liquifier.setStEthParDepositor(address(0), true);

        vm.prank(multisig);
        vm.expectRevert(Liquifier.AddressZero.selector);
        liquifier.setStEthParDepositor(address(0), false);
    }

    // -----------------------------------------------------------------------
    // Mint amounts with Curve quoting on and Curve at a discount
    // -----------------------------------------------------------------------

    function test_deposit_marketDepositor_mintsCurveValueLessDiscount() public {
        uint256 minted = _deposit(marketDepositor, 10 ether, 0);
        assertEq(minted, _discounted(10 ether * CURVE_RATE / 1e18));
        assertEq(pool.lastRecipient(), marketDepositor);
    }

    function test_deposit_parDepositor_mintsOneToOneLessDiscount() public {
        uint256 minted = _deposit(parDepositor, 10 ether, 0);
        assertEq(minted, _discounted(10 ether));
        assertEq(pool.lastRecipient(), parDepositor);
    }

    function test_deposit_afterRemoval_backToMarketRate() public {
        vm.prank(multisig);
        liquifier.setStEthParDepositor(parDepositor, false);

        uint256 minted = _deposit(parDepositor, 10 ether, 0);
        assertEq(minted, _discounted(10 ether * CURVE_RATE / 1e18));
    }

    function test_deposit_parDepositor_countsParValueAgainstCap() public {
        uint256 minted = _deposit(parDepositor, 10 ether, 0);
        (,,,,,,,, uint96 totalDepositedThisPeriod, uint96 totalDeposited,) = liquifier.tokenInfos(address(stEth));
        assertEq(totalDepositedThisPeriod, minted);
        assertEq(totalDeposited, minted);
    }

    function test_quoteViews_matchDepositPath() public view {
        assertEq(liquifier.quoteByDiscountedValueFor(parDepositor, address(stEth), 1 ether, 0), _discounted(1 ether));
        assertEq(liquifier.quoteByDiscountedValueFor(marketDepositor, address(stEth), 1 ether, 0), _discounted(CURVE_RATE));
        // Views without a depositor keep returning the market rate.
        assertEq(liquifier.quoteByMarketValue(address(stEth), 1 ether), CURVE_RATE);
        assertEq(liquifier.quoteByDiscountedValue(address(stEth), 1 ether, 0), _discounted(CURVE_RATE));
    }

    // -----------------------------------------------------------------------
    // Par depositors still go through every check
    // -----------------------------------------------------------------------

    function test_deposit_parDepositor_revertsOnStaleFeed() public {
        feed.set(int256(1 ether), block.timestamp - STALE_WINDOW - 1);
        _expectDepositRevert(parDepositor, Liquifier.StalePriceFeed.selector);
        _expectDepositRevert(marketDepositor, Liquifier.StalePriceFeed.selector);
    }

    function test_deposit_parDepositor_revertsOnInvalidFeedAnswer() public {
        feed.set(int256(0), block.timestamp);
        _expectDepositRevert(parDepositor, Liquifier.InvalidPriceFeed.selector);
        _expectDepositRevert(marketDepositor, Liquifier.InvalidPriceFeed.selector);
    }

    function test_deposit_parDepositor_revertsBelowPriceThreshold() public {
        feed.set(int256(1 ether - MAX_PRICE_THRESHOLD - 1), block.timestamp);
        _expectDepositRevert(parDepositor, Liquifier.InvalidStEthPrice.selector);
        _expectDepositRevert(marketDepositor, Liquifier.InvalidStEthPrice.selector);
    }

    function test_deposit_parDepositor_revertsOnCurveChainlinkDeviation() public {
        // Curve 0.90 vs Chainlink 1.0: deviation ~1111 bps > 500 bps.
        curve.set(0.9 ether);
        _expectDepositRevert(parDepositor, Liquifier.InvalidStEthPrice.selector);
        _expectDepositRevert(marketDepositor, Liquifier.InvalidStEthPrice.selector);
    }

    function test_deposit_parDepositor_minOutAmountEnforced() public {
        uint256 expected = _discounted(10 ether);
        stEth.mint(parDepositor, 10 ether);
        vm.startPrank(parDepositor);
        stEth.approve(address(liquifier), 10 ether);
        vm.expectRevert(Liquifier.InvalidSlippage.selector);
        liquifier.depositWithERC20(address(stEth), 10 ether, expected + 1, address(0));
        vm.stopPrank();

        assertEq(_deposit(parDepositor, 10 ether, expected), expected);
    }

    function test_deposit_parDepositor_discountFollowsTokenSetting() public {
        vm.prank(timelock);
        liquifier.updateDiscountInBasisPoints(address(stEth), 300);
        assertEq(_deposit(parDepositor, 10 ether, 0), 10 ether * (BPS - 300) / BPS);
    }

    // -----------------------------------------------------------------------
    // Curve quoting off: everyone gets 1:1 as before
    // -----------------------------------------------------------------------

    function test_deposit_curveOff_bothOneToOne() public {
        vm.prank(multisig);
        liquifier.updateQuoteStEthWithCurve(false);

        assertEq(_deposit(marketDepositor, 10 ether, 0), _discounted(10 ether));
        assertEq(_deposit(parDepositor, 10 ether, 0), _discounted(10 ether));
    }

    // -----------------------------------------------------------------------
    // Fuzz
    // -----------------------------------------------------------------------

    function testFuzz_deposit_mintAmount(uint256 curveRate, bool isPar, uint256 amount) public {
        curveRate = bound(curveRate, 0.9 ether, 1.1 ether);
        amount = bound(amount, 1 gwei, 1_000 ether);
        curve.set(curveRate);

        address depositor = isPar ? parDepositor : marketDepositor;
        uint256 curveOut = amount * curveRate / 1e18;
        uint256 deviation = amount > curveOut ? amount - curveOut : curveOut - amount;

        // Chainlink is at par, so the deviation check compares Curve against `amount`.
        if (deviation * BPS / curveOut > MAX_DEVIATION_BPS) {
            _expectDepositRevertAmount(depositor, amount, Liquifier.InvalidStEthPrice.selector);
            return;
        }

        uint256 base = isPar ? amount : (curveOut < amount ? curveOut : amount);
        assertEq(_deposit(depositor, amount, 0), _discounted(base));
        assertLe(liquifier.quoteByDiscountedValueFor(marketDepositor, address(stEth), amount, 0), _discounted(amount));
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    function _discounted(uint256 value) internal pure returns (uint256) {
        return (BPS - DISCOUNT_BPS) * value / BPS;
    }

    function _deposit(address depositor, uint256 amount, uint256 minOut) internal returns (uint256) {
        stEth.mint(depositor, amount);
        vm.startPrank(depositor);
        stEth.approve(address(liquifier), amount);
        liquifier.depositWithERC20(address(stEth), amount, minOut, address(0));
        vm.stopPrank();
        return pool.lastAmount();
    }

    function _expectDepositRevert(address depositor, bytes4 selector) internal {
        _expectDepositRevertAmount(depositor, 1 ether, selector);
    }

    function _expectDepositRevertAmount(address depositor, uint256 amount, bytes4 selector) internal {
        stEth.mint(depositor, amount);
        vm.startPrank(depositor);
        stEth.approve(address(liquifier), amount);
        vm.expectRevert(selector);
        liquifier.depositWithERC20(address(stEth), amount, 0, address(0));
        vm.stopPrank();
    }
}
