// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import {ValidatorFundingUpgrade} from "@scripts/upgrades/validator-funding/ValidatorFundingUpgrade.s.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {IEtherFiOracle} from "@etherfi/oracle/interfaces/IEtherFiOracle.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {IWithdrawRequestNFT} from "@etherfi/withdrawals/interfaces/IWithdrawRequestNFT.sol";

/// The 10-field report the live (pre-upgrade) oracle and admin take.
struct LegacyOracleReport {
    uint32 consensusVersion;
    uint32 refSlotFrom;
    uint32 refSlotTo;
    uint32 refBlockFrom;
    uint32 refBlockTo;
    int128 accruedRewards;
    uint128 protocolFees;
    uint256[] validatorsToApprove;
    uint32 lastFinalizedWithdrawalRequestId;
    uint128 finalizedWithdrawalAmount;
}

interface ILegacyOracle {
    function submitReport(LegacyOracleReport calldata report) external returns (bool);
}

interface ILegacyAdmin {
    function executeTasks(LegacyOracleReport calldata report) external;
}

interface INodesManagerLink {
    function linkPubkeyToNode(bytes calldata pubkey, address nodeAddress, uint256 legacyId) external;
}

contract UpgradeNodeStub {
    function getEigenPod() external pure returns (address) {
        return address(0);
    }
}

/// Runs the real upgrade proposals from script/upgrades/validator-funding on a mainnet fork:
/// the guard against a report in flight, the upgrade batch, the cap call, and a funding report.
contract ValidatorFundingUpgradeTest is Test {
    bytes32 internal constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");
    address internal constant ORACLE_OPS = 0x62A44D2493AfC2B25B51b01706Ed7Ea10cF80e34;

    ValidatorFundingUpgrade internal upgrade;
    EtherFiOracle internal oracle;
    EtherFiAdmin internal admin;
    LiquidityPool internal lp;
    address[] internal members;

    function setUp() public {
        vm.selectFork(vm.createFork(vm.envString("MAINNET_RPC_URL")));
        upgrade = new ValidatorFundingUpgrade();
        oracle = EtherFiOracle(upgrade.ETHERFI_ORACLE());
        admin = EtherFiAdmin(upgrade.ETHERFI_ADMIN());
        lp = LiquidityPool(payable(upgrade.LIQUIDITY_POOL()));
        assertEq(oracle.lastPublishedReportRefSlot(), admin.lastHandledReportRefSlot(), "fork block has a report in flight");
        // Both upgrade hooks are reinitializer(2): they run only while _initialized (slot 0, byte 0) is 1.
        assertEq(uint8(uint256(vm.load(address(oracle), bytes32(0)))), 1, "EtherFiOracle _initialized");
        assertEq(uint8(uint256(vm.load(address(admin), bytes32(0)))), 1, "EtherFiAdmin _initialized");

        // Four fresh committee members with quorum 4, so the test controls consensus.
        uint32[4] memory quorums = [uint32(3), 3, 4, 4];
        address operatingTimelock = upgrade.OPERATING_TIMELOCK();
        for (uint256 i = 0; i < 4; i++) {
            members.push(makeAddr(string(abi.encodePacked("member", vm.toString(i)))));
            vm.prank(operatingTimelock);
            oracle.addCommitteeMember(members[i], quorums[i]);
        }
    }

    function _execute(address timelock, ValidatorFundingUpgrade.Batch memory b) external {
        vm.startPrank(timelock);
        for (uint256 i = 0; i < b.targets.length; i++) {
            (bool ok, bytes memory ret) = b.targets[i].call{value: b.values[i]}(b.data[i]);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        vm.stopPrank();
    }

    /// Moves past the next report slot's finality, returning the report block stamp.
    function _nextWindow() internal returns (uint32 slotFrom, uint32 slotTo, uint32 blockFrom) {
        uint256 slots = uint256(oracle.reportPeriodSlot()) + 4 * 32;
        vm.roll(block.number + slots);
        vm.warp(block.timestamp + slots * 12);
        (slotFrom, slotTo, blockFrom) = oracle.blockStampForNextReport();
    }

    function _waitPostReport() internal {
        uint256 slots = uint256(admin.postReportWaitTimeInSlots()) + 1;
        vm.roll(block.number + slots);
        vm.warp(block.timestamp + slots * 12);
    }

    function _publishLegacyEmptyReport() internal returns (LegacyOracleReport memory r) {
        (r.refSlotFrom, r.refSlotTo, r.refBlockFrom) = _nextWindow();
        r.consensusVersion = oracle.consensusVersion();
        r.refBlockTo = uint32(block.number - 1);
        r.lastFinalizedWithdrawalRequestId = IWithdrawRequestNFT(upgrade.WITHDRAW_REQUEST_NFT()).lastFinalizedRequestId();
        for (uint256 i = 0; i < members.length; i++) {
            vm.prank(members[i]);
            ILegacyOracle(address(oracle)).submitReport(r);
        }
        assertGt(oracle.lastPublishedReportRefSlot(), admin.lastHandledReportRefSlot(), "report published, not handled");
    }

    function test_upgradeRevertsWhileReportInFlightThenSucceeds() public {
        ValidatorFundingUpgrade.Implementations memory impls = upgrade.deployImplementations();
        ValidatorFundingUpgrade.Batch memory batch = upgrade.upgradeBatch(impls);
        address oldAdminImpl = admin.getImplementation();

        address oldOracleImpl = oracle.getImplementation();
        address upgradeTimelock = upgrade.UPGRADE_TIMELOCK();
        LegacyOracleReport memory r = _publishLegacyEmptyReport();
        uint32 version = oracle.consensusVersion();
        vm.expectRevert(EtherFiAdmin.ReportInFlight.selector);
        this._execute(upgradeTimelock, batch);
        assertEq(admin.getImplementation(), oldAdminImpl, "batch reverted as a whole");
        assertEq(oracle.getImplementation(), oldOracleImpl, "oracle keeps the old report layout");
        assertEq(oracle.consensusVersion(), version, "and the old version");

        _waitPostReport();
        ILegacyAdmin(address(admin)).executeTasks(r);
        this._execute(upgradeTimelock, batch);
        assertEq(admin.getImplementation(), impls.admin);
        assertEq(lp.getImplementation(), impls.liquidityPool);
        assertEq(oracle.getImplementation(), impls.oracle);
        assertEq(oracle.consensusVersion(), version + 1, "new layout and new version land in one batch");
    }

    /// The full rollout: upgrade batch, then the operating batch (consensus version and cap), then a
    /// new-format report funds a validator through the oracle path.
    function test_rolloutThenOracleFundsAValidator() public {
        ValidatorFundingUpgrade.Implementations memory impls = upgrade.deployImplementations();
        uint32 versionBefore = oracle.consensusVersion();
        this._execute(upgrade.UPGRADE_TIMELOCK(), upgrade.upgradeBatch(impls));
        // Right after the upgrade batch, before the operating batch: new layout, new version, cap 0.
        assertEq(oracle.getImplementation(), impls.oracle);
        assertEq(oracle.consensusVersion(), versionBefore + 1);
        assertEq(admin.maxValidatorFundingAmountPerDay(), 0, "cap starts at 0");
        this._execute(upgrade.OPERATING_TIMELOCK(), upgrade.operatingBatch());
        assertEq(admin.maxValidatorFundingAmountPerDay(), upgrade.VALIDATOR_FUNDING_CAP_PER_DAY());

        bytes memory pubkey = abi.encodePacked(keccak256("upgrade-test-pk"), bytes16(keccak256("upgrade-test-pk2")));
        address node = address(new UpgradeNodeStub());
        INodesManagerLink nodesManager = INodesManagerLink(upgrade.ETHERFI_NODES_MANAGER());
        vm.prank(upgrade.STAKING_MANAGER());
        nodesManager.linkPubkeyToNode(pubkey, node, uint256(keccak256("legacy-id")));

        uint256 amount = 31 ether;
        vm.deal(address(this), amount);
        lp.deposit{value: amount}();

        IEtherFiOracle.OracleReport memory report;
        (report.refSlotFrom, report.refSlotTo, report.refBlockFrom) = _nextWindow();
        report.consensusVersion = oracle.consensusVersion();
        report.refBlockTo = uint32(block.number - 1);
        report.lastFinalizedWithdrawalRequestId = IWithdrawRequestNFT(upgrade.WITHDRAW_REQUEST_NFT()).lastFinalizedRequestId();
        report.validatorsToApprove = new uint256[](1);
        report.validatorsToApprove[0] = uint256(sha256(abi.encodePacked(pubkey, bytes16(0))));
        report.validatorFundingAmounts = new uint256[](1);
        report.validatorFundingAmounts[0] = amount;
        for (uint256 i = 0; i < members.length; i++) {
            vm.prank(members[i]);
            oracle.submitReport(report);
        }
        _waitPostReport();
        admin.executeTasks(report);

        bytes[] memory pubkeys = new bytes[](1);
        pubkeys[0] = pubkey;
        uint256 pooledBefore = lp.getTotalPooledEther();
        vm.recordLogs();
        bytes32 reportHash = oracle.generateReportHash(report);
        vm.prank(ORACLE_OPS);
        admin.executeValidatorApprovalTask(reportHash, report.validatorsToApprove, report.validatorFundingAmounts, pubkeys);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 deposits;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != DEPOSIT_EVENT) continue;
            (bytes memory pk, bytes memory wc,,,) = abi.decode(logs[i].data, (bytes, bytes, bytes, bytes, bytes));
            assertEq(pk, pubkey);
            assertEq(wc, abi.encodePacked(bytes1(0x02), bytes11(0), node));
            deposits++;
        }
        assertEq(deposits, 1);
        assertEq(lp.getTotalPooledEther(), pooledBefore, "funding leaves pooled ETH unchanged");

        // The removed direct path: the oracle-ops key can't fund on its own.
        vm.prank(ORACLE_OPS);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        lp.fundValidators(new IStakingManager.ValidatorFunding[](0));
    }
}
