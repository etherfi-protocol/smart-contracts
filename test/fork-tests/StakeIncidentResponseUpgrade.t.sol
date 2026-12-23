// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {UUPSUpgradeable} from "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {EETH} from "@etherfi/core/EETH.sol";
import {Liquifier} from "@etherfi/deposits/Liquifier.sol";
import {LiquidRefer} from "@etherfi/deposits/LiquidRefer.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {EtherFiRedemptionManager} from "@etherfi/withdrawals/EtherFiRedemptionManager.sol";
import {WithdrawRequestNFT} from "@etherfi/withdrawals/WithdrawRequestNFT.sol";
import {IDelegationManager} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {StuckWithdrawals} from "@scripts/upgrades/liquifier-stuck-withdrawal-recovery/StuckWithdrawals.sol";

import {StakeIncidentResponseParams} from "@scripts/upgrades/stake-incident-response/Params.s.sol";
import {DeployStakeIncidentResponse} from "@scripts/upgrades/stake-incident-response/Deploy.s.sol";
import {StakeIncidentResponseTransactions} from "@scripts/upgrades/stake-incident-response/Transactions.s.sol";

interface IPendingWithdrawals {
    function pendingWithdrawals(bytes32 withdrawalRoot) external view returns (bool);
}

/// @notice Runs the stake incident-response rollout end to end on a mainnet fork, through the
///         exact code in script/upgrades/stake-incident-response: Deploy.deployAll, then
///         Transactions.buildPlan and rehearse (schedule both timelocks, wait the live delay,
///         pre-upgrade multisig, upgrade batch, operating batch, post-upgrade multisig,
///         LiquidRefer owner upgrade, oracle unpause). Then checks the end state and smoke-tests
///         user and guardian flows on the upgraded contracts.
/// Requires MAINNET_RPC_URL. Forks the latest block.
contract StakeIncidentResponseUpgradeForkTest is Test {
    DeployStakeIncidentResponse internal deployer;
    StakeIncidentResponseTransactions internal txs;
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
        deployer = new DeployStakeIncidentResponse();
        txs = new StakeIncidentResponseTransactions();

        _recordStuckWithdrawalPayouts();
        consensusVersionBefore = EtherFiOracle(txs.ETHERFI_ORACLE()).consensusVersion();

        impls = deployer.deployAll();
        txs.verifyImplementations(impls);
        StakeIncidentResponseTransactions.Plan memory plan = txs.buildPlan(impls, onCallSafe);
        txs.rehearse(plan);
    }

    // ---------------------------------------------------------------- end state

    function test_endState_matchesTransactionsScriptChecks() public view {
        txs.verifyEndState(impls, onCallSafe, StakeIncidentResponseTransactions.Expected(consensusVersionBefore + 1));
    }

    function test_everyProxyPointsAtItsNewImplementation() public view {
        for (uint256 i = 0; i < 21; i++) {
            if (i == uint256(_id("LiquifierStuckWithdrawalRecovery"))) continue;
            address proxy = txs.proxyOf(_impl(i));
            assertEq(_implementationOf(proxy), impls[i], txs.implName(_impl(i)));
        }
    }

    function test_liquidRefer_onlyUpgradeTimelockCanUpgradeAfterwards() public {
        address lr = 0x1d536713E681B3679f6201f0aD0f83d79eff3ede;
        address newImpl = impls[uint256(_id("LiquidRefer"))];
        assertEq(_implementationOf(lr), newImpl, "LiquidRefer upgraded");
        assertEq(LiquidRefer(lr).owner(), txs.ETHERFI_OPERATING_ADMIN(), "owner kept");

        vm.prank(txs.ETHERFI_OPERATING_ADMIN());
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        UUPSUpgradeable(lr).upgradeTo(newImpl);

        vm.prank(txs.UPGRADE_TIMELOCK());
        UUPSUpgradeable(lr).upgradeTo(newImpl);

        // The owner keeps pause.
        vm.prank(txs.ETHERFI_OPERATING_ADMIN());
        LiquidRefer(lr).pause();
    }

    function test_parametersAndRoles() public view {
        EtherFiOracle oracle = EtherFiOracle(txs.ETHERFI_ORACLE());
        assertEq(oracle.pauseUntilDuration(), 1 days, "oracle pauseUntilDuration");
        assertEq(oracle.consensusVersion(), consensusVersionBefore + 1, "consensus version bumped once");
        assertFalse(oracle.paused(), "oracle unpaused at the end");
        assertEq(EtherFiAdmin(txs.ETHERFI_ADMIN()).maxValidatorFundingAmountPerDay(), 20_000 ether, "funding cap");
        assertTrue(Liquifier(payable(txs.LIQUIFIER())).quoteStEthWithCurve(), "Curve quoting on");

        RoleRegistry rr = RoleRegistry(txs.ROLE_REGISTRY());
        bytes32 sg = rr.SUPER_GUARDIAN_ROLE();
        assertTrue(rr.hasRole(sg, onCallSafe), "on-call Safe is super guardian");
        assertTrue(rr.hasRole(sg, txs.ETHERFI_OPERATING_ADMIN()), "operating multisig stays super guardian");
        assertFalse(rr.hasRole(sg, 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3), "exec guardian removed from super guardian");
        assertTrue(
            rr.hasRole(rr.GUARDIAN_ROLE(), 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3), "exec guardian keeps guardian"
        );
    }

    // ---------------------------------------------------------------- smoke checks

    function test_smoke_depositAndRequestWithdraw() public {
        LiquidityPool lp = LiquidityPool(payable(txs.LIQUIDITY_POOL()));
        EETH eETH = EETH(txs.EETH());
        WithdrawRequestNFT nft = WithdrawRequestNFT(payable(txs.WITHDRAW_REQUEST_NFT()));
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
        LiquidityPool lp = LiquidityPool(payable(txs.LIQUIDITY_POOL()));
        EETH eETH = EETH(txs.EETH());
        WithdrawRequestNFT nft = WithdrawRequestNFT(payable(txs.WITHDRAW_REQUEST_NFT()));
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
        LiquidityPool lp = LiquidityPool(payable(txs.LIQUIDITY_POOL()));
        EETH eETH = EETH(txs.EETH());
        EtherFiRedemptionManager rm = EtherFiRedemptionManager(payable(txs.ETHERFI_REDEMPTION_MANAGER()));
        address eth = rm.ETH_ADDRESS();

        // Live instant liquidity sits below the low watermark; add enough to clear it.
        address whale = makeAddr("liquidityWhale");
        vm.deal(whale, 100_000 ether);
        vm.prank(whale);
        lp.deposit{value: 100_000 ether}();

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
        LiquidityPool lp = LiquidityPool(payable(txs.LIQUIDITY_POOL()));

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
        EtherFiOracle oracle = EtherFiOracle(txs.ETHERFI_ORACLE());
        vm.prank(0x9AF1298993DC1f397973C62A5D47a284CF76844D);
        oracle.pauseUntil();
        assertEq(oracle.pausedUntil(), block.timestamp + 1 days, "oracle timed pause");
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

    function _impl(uint256 i) internal pure returns (StakeIncidentResponseParams.Impl) {
        return StakeIncidentResponseParams.Impl(i);
    }

    function _id(string memory name) internal view returns (StakeIncidentResponseParams.Impl) {
        for (uint256 i = 0; i < 21; i++) {
            if (keccak256(bytes(txs.implName(_impl(i)))) == keccak256(bytes(name))) return _impl(i);
        }
        revert("unknown implementation name");
    }
}
