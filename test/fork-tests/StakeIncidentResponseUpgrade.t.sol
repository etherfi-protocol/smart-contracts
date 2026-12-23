// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {UUPSUpgradeable} from "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

import {PausableUntil} from "@etherfi/governance/utils/PausableUntil.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {EETH as EETHToken} from "@etherfi/core/EETH.sol";
import {Liquifier} from "@etherfi/deposits/Liquifier.sol";
import {LiquidRefer} from "@etherfi/deposits/LiquidRefer.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {EtherFiRedemptionManager} from "@etherfi/withdrawals/EtherFiRedemptionManager.sol";
import {WithdrawRequestNFT} from "@etherfi/withdrawals/WithdrawRequestNFT.sol";
import {IDelegationManager} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {StuckWithdrawals} from "@scripts/upgrades/liquifier-stuck-withdrawal-recovery/StuckWithdrawals.sol";

import {StakeIncidentResponseTransactions} from "@scripts/upgrades/stake-incident-response/Transactions.s.sol";

interface IPendingWithdrawals {
    function pendingWithdrawals(bytes32 withdrawalRoot) external view returns (bool);
}

/// @notice Runs the stake incident-response rollout end to end on a mainnet fork, through the
///         exact code in script/upgrades/stake-incident-response: Deploy.deployAll, then
///         Transactions.buildPlan and rehearse (schedule both timelocks, wait the live delay,
///         upgrade batch, operating batch, post-upgrade multisig, LiquidRefer owner upgrade). Then checks the end state and smoke-tests
///         user and guardian flows on the upgraded contracts.
/// Requires MAINNET_RPC_URL. Forks the latest block.
/// @dev Inherits the script (instead of deploying it with `new`) because the script embeds the
///      creation code of all 21 implementations and is too large to deploy inside a test.
contract StakeIncidentResponseUpgradeForkTest is Test, StakeIncidentResponseTransactions {
    address[21] internal impls;
    address internal onCallSafe = makeAddr("onCallSafe");
    uint32 internal consensusVersionBefore;

    // Stuck-withdrawal payouts, aggregated per (staker, token) before the rollout.
    address[] internal payStakers;
    IERC20[] internal payTokens;
    uint256[] internal payExpected;
    uint256[] internal payBefore;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"));
        _recordStuckWithdrawalPayouts();
        consensusVersionBefore = EtherFiOracle(ETHERFI_ORACLE).consensusVersion();

        impls = deployAll();
        verifyImplementations(impls);
        rehearse(buildPlan(impls, onCallSafe));
    }

    /// Sample whitelist entries (the real lists are empty until BD sends them), so the rehearsal
    /// proves the post-upgrade multisig can add both and verifyEndState checks them.
    function stEthParDepositors() internal pure override returns (address[] memory list) {
        list = new address[](1);
        list[0] = address(0xBD01);
    }

    function customStEthFees() internal pure override returns (CustomStEthFee[] memory list) {
        list = new CustomStEthFee[](2);
        list[0] = CustomStEthFee(address(0xBD02), 0);
        list[1] = CustomStEthFee(address(0xBD03), 100);
    }

    // ---------------------------------------------------------------- end state

    function test_endState_matchesTransactionsScriptChecks() public view {
        verifyEndState(impls, onCallSafe, Expected(consensusVersionBefore + 1));
    }

    function test_everyProxyPointsAtItsNewImplementation() public view {
        for (uint256 i = 0; i < 21; i++) {
            if (i == uint256(_id("LiquifierStuckWithdrawalRecovery"))) continue;
            address proxy = proxyOf(_impl(i));
            assertEq(_implementationOf(proxy), impls[i], implName(_impl(i)));
        }
    }

    function test_liquidRefer_onlyUpgradeTimelockCanUpgradeAfterwards() public {
        address lr = 0x1d536713E681B3679f6201f0aD0f83d79eff3ede;
        address newImpl = impls[uint256(_id("LiquidRefer"))];
        assertEq(_implementationOf(lr), newImpl, "LiquidRefer upgraded");
        assertEq(LiquidRefer(lr).owner(), ETHERFI_OPERATING_ADMIN, "owner kept");

        vm.prank(ETHERFI_OPERATING_ADMIN);
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        UUPSUpgradeable(lr).upgradeTo(newImpl);

        vm.prank(UPGRADE_TIMELOCK);
        UUPSUpgradeable(lr).upgradeTo(newImpl);

        // The owner keeps pause.
        vm.prank(ETHERFI_OPERATING_ADMIN);
        LiquidRefer(lr).pause();
    }

    function test_parametersAndRoles() public view {
        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        address[13] memory pausable = [
            EETH, WEETH, ETHERFI_ORACLE, LIQUIDITY_POOL, LIQUIFIER, ETHERFI_RESTAKER, CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR,
            WITHDRAW_REQUEST_NFT, ETHERFI_REDEMPTION_MANAGER, PRIORITY_WITHDRAWAL_QUEUE, WEETH_WITHDRAW_ADAPTER,
            AUCTION_MANAGER, ETHERFI_NODES_MANAGER
        ];
        for (uint256 i = 0; i < pausable.length; i++) {
            assertEq(PausableUntil(pausable[i]).pauseUntilDuration(), 8 hours, "pauseUntilDuration");
        }
        assertEq(oracle.consensusVersion(), consensusVersionBefore + 1, "consensus version bumped once");
        assertFalse(oracle.paused(), "oracle never paused");
        assertEq(EtherFiAdmin(ETHERFI_ADMIN).maxValidatorFundingAmountPerDay(), 20_000 ether, "funding cap");
        assertTrue(Liquifier(payable(LIQUIFIER)).quoteStEthWithCurve(), "Curve quoting on");

        RoleRegistry rr = RoleRegistry(ROLE_REGISTRY);
        bytes32 sg = rr.SUPER_GUARDIAN_ROLE();
        assertTrue(rr.hasRole(sg, onCallSafe), "on-call Safe is super guardian");
        assertTrue(rr.hasRole(sg, ETHERFI_OPERATING_ADMIN), "operating multisig stays super guardian");
        assertFalse(rr.hasRole(sg, 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3), "exec guardian removed from super guardian");
        assertTrue(
            rr.hasRole(rr.GUARDIAN_ROLE(), 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3), "exec guardian keeps guardian"
        );
    }

    // ---------------------------------------------------------------- smoke checks

    function test_smoke_depositAndRequestWithdraw() public {
        LiquidityPool lp = LiquidityPool(payable(LIQUIDITY_POOL));
        EETHToken eETH = EETHToken(EETH);
        WithdrawRequestNFT nft = WithdrawRequestNFT(payable(WITHDRAW_REQUEST_NFT));
        address user = makeAddr("depositor");
        vm.deal(user, 10 ether);

        vm.startPrank(user);
        lp.deposit{value: 10 ether}();
        assertApproxEqAbs(eETH.balanceOf(user), 10 ether, 2, "eETH minted");
        eETH.approve(address(lp), 1 ether);
        uint256 id = lp.requestWithdraw(user, 1 ether);
        vm.stopPrank();

        assertEq(nft.ownerOf(id), user, "request NFT minted");
        assertEq(nft.getRequest(id).amountOfEEth, 1 ether, "request amount");
    }

    function test_smoke_requestWithdrawBatchSplits() public {
        LiquidityPool lp = LiquidityPool(payable(LIQUIDITY_POOL));
        EETHToken eETH = EETHToken(EETH);
        WithdrawRequestNFT nft = WithdrawRequestNFT(payable(WITHDRAW_REQUEST_NFT));
        uint256 max = lp.maxWithdrawAmount();
        uint256 amount = 2 * max + 5 ether;
        address user = makeAddr("batchWithdrawer");
        vm.deal(user, amount + 1 ether);

        vm.startPrank(user);
        lp.deposit{value: amount + 1 ether}();
        eETH.approve(address(lp), amount);
        uint256[] memory ids = lp.requestWithdrawBatch(user, amount);
        vm.stopPrank();

        assertEq(ids.length, 3, "chunk count");
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(nft.ownerOf(ids[i]), user);
            total += nft.getRequest(ids[i]).amountOfEEth;
        }
        assertEq(nft.getRequest(ids[0]).amountOfEEth, max, "first chunk is max");
        assertEq(total, amount, "chunks sum to the request");
    }

    function test_smoke_ethRedemption() public {
        LiquidityPool lp = LiquidityPool(payable(LIQUIDITY_POOL));
        EETHToken eETH = EETHToken(EETH);
        EtherFiRedemptionManager rm = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER));
        address eth = rm.ETH_ADDRESS();

        // Live instant liquidity (about 400 ETH) sits below the 1% low watermark, and a large
        // deposit would trip the eETH mint rate limit. Lowering the watermark is a loosening, so
        // the operating timelock does it, as governance would.
        vm.prank(OPERATING_TIMELOCK);
        rm.setLowWatermarkInBpsOfTvl(0, eth);

        address user = makeAddr("redeemer");
        vm.deal(user, 2 ether);
        vm.startPrank(user);
        lp.deposit{value: 2 ether}();
        assertTrue(rm.canRedeem(1 ether, eth), "redemption has liquidity");
        eETH.approve(address(rm), 1 ether);
        uint256 ethBefore = user.balance;
        rm.redeemEEth(1 ether, user, eth);
        vm.stopPrank();

        assertGt(user.balance - ethBefore, 0.99 ether, "ETH paid out net of the exit fee");
    }

    function test_smoke_superGuardianPauses_execGuardianCannot() public {
        LiquidityPool lp = LiquidityPool(payable(LIQUIDITY_POOL));

        vm.prank(0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3);
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        lp.pause();

        vm.prank(onCallSafe);
        lp.pause();
        assertTrue(lp.paused(), "on-call Safe paused the pool");

        address user = makeAddr("blockedDepositor");
        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert();
        lp.deposit{value: 1 ether}();

        vm.prank(onCallSafe);
        lp.unpause();
        assertFalse(lp.paused(), "on-call Safe unpaused the pool");

        // The oracle's new timed pause, from the guardian, lasts the configured duration.
        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        vm.prank(0x9AF1298993DC1f397973C62A5D47a284CF76844D);
        oracle.pauseUntil();
        assertEq(oracle.pausedUntil(), block.timestamp + 8 hours, "oracle timed pause");
    }

    function test_stuckWithdrawalRecovery_paidStakers() public view {
        (, bytes32[] memory roots) = StuckWithdrawals.all();
        IPendingWithdrawals dm = IPendingWithdrawals(0x39053D51B77DC0d36036Fc1fCc8Cb819df8Ef37A);
        for (uint256 i = 0; i < roots.length; i++) {
            assertFalse(dm.pendingWithdrawals(roots[i]), "root completed");
        }
        for (uint256 i = 0; i < payStakers.length; i++) {
            // stETH share math can round down by a few wei per transfer.
            assertApproxEqAbs(
                payTokens[i].balanceOf(payStakers[i]) - payBefore[i], payExpected[i], 4, "staker received underlying"
            );
        }
    }

    // ---------------------------------------------------------------- helpers

    function _recordStuckWithdrawalPayouts() internal {
        (IDelegationManager.Withdrawal[] memory w,) = StuckWithdrawals.all();
        for (uint256 i = 0; i < w.length; i++) {
            IERC20 token = w[i].strategies[0].underlyingToken();
            uint256 amount = w[i].strategies[0].sharesToUnderlyingView(w[i].scaledShares[0]);
            bool found;
            for (uint256 j = 0; j < payStakers.length; j++) {
                if (payStakers[j] == w[i].staker && payTokens[j] == token) {
                    payExpected[j] += amount;
                    found = true;
                    break;
                }
            }
            if (!found) {
                payStakers.push(w[i].staker);
                payTokens.push(token);
                payExpected.push(amount);
                payBefore.push(token.balanceOf(w[i].staker));
            }
        }
    }

    function _implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc))));
    }

    function _impl(uint256 i) internal pure returns (Impl) {
        return Impl(i);
    }

    function _id(string memory name) internal view returns (Impl) {
        for (uint256 i = 0; i < 21; i++) {
            if (keccak256(bytes(implName(_impl(i)))) == keccak256(bytes(name))) return _impl(i);
        }
        revert("unknown implementation name");
    }
}
