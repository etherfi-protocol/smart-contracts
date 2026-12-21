// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "@tests/TestSetup.sol";

/// Stands in for an EtherFiNode: StakingManager only asks a linked node for its EigenPod.
contract FundingNodeStub {
    address public immutable pod;

    constructor(address _pod) {
        pod = _pod;
    }

    function getEigenPod() external view returns (address) {
        return pod;
    }
}

/// Shared helpers for the funding tests and the funding invariant handler.
abstract contract ValidatorFundingFixture is TestSetup {
    bytes32 internal constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");

    uint256 internal nextLegacyId = 1_000_000;

    struct Deposit {
        bytes pubkey;
        bytes credentials;
        uint256 amount;
        bytes signature;
    }

    function _setUpFunding() internal {
        setUpTests();
        vm.roll(0);
        // One committee member reaches consensus alone.
        vm.prank(owner);
        etherFiOracleInstance.manageCommitteeMember(bob, false, 1);
        vm.startPrank(alice);
        etherFiAdminInstance.updateMaxFinalizedWithdrawalAmountPerDay(10_000 ether);
        etherFiAdminInstance.updateMaxValidatorFundingAmountPerDay(1_000_000 ether);
        vm.stopPrank();
        _moveClock(1024 + 2 * 32);
    }

    function _pubkey(uint256 seed) internal pure returns (bytes memory pk) {
        pk = abi.encodePacked(keccak256(abi.encode("pk", seed)), bytes16(keccak256(abi.encode("pk2", seed))));
    }

    function _idOf(bytes memory pk) internal pure returns (uint256) {
        return uint256(sha256(abi.encodePacked(pk, bytes16(0))));
    }

    function _newNode(bool withPod) internal returns (address) {
        address pod = withPod ? address(uint160(uint256(keccak256(abi.encode("pod", nextLegacyId))))) : address(0);
        return address(new FundingNodeStub(pod));
    }

    function _link(bytes memory pk, address node) internal {
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(pk, node, nextLegacyId++);
    }

    function _expectedCredentials(address node) internal view returns (bytes memory) {
        address pod = FundingNodeStub(node).pod();
        return abi.encodePacked(bytes1(0x02), bytes11(0), pod == address(0) ? node : pod);
    }

    function _fundLp(uint256 amount) internal {
        address depositor = address(0xD0D0);
        vm.deal(depositor, amount);
        vm.prank(depositor);
        liquidityPoolInstance.deposit{value: amount}();
    }

    function _fundingReport(uint256[] memory ids, uint256[] memory amounts)
        internal
        view
        returns (IEtherFiOracle.OracleReport memory report)
    {
        report = _emptyOracleReport();
        report.validatorsToApprove = ids;
        report.validatorFundingAmounts = amounts;
    }

    /// Reaches consensus on the next report window. Returns the report hash.
    function _publish(IEtherFiOracle.OracleReport memory report) internal returns (bytes32) {
        _moveClock(1024);
        _initReportBlockStamp(report);
        uint32 currentEpoch = etherFiOracleInstance.computeSlotAtTimestamp(block.timestamp) / 32;
        uint32 reportEpoch = report.refSlotTo / 32 + 3;
        if (currentEpoch < reportEpoch) _moveClock(int256(uint256(32 * (reportEpoch - currentEpoch))));
        vm.prank(alice);
        etherFiOracleInstance.submitReport(report);
        _moveClock(int256(uint256(etherFiAdminInstance.postReportWaitTimeInSlots()) + 1));
        return etherFiOracleInstance.generateReportHash(report);
    }

    function _publishAndExecute(IEtherFiOracle.OracleReport memory report) internal returns (bytes32 reportHash) {
        reportHash = _publish(report);
        etherFiAdminInstance.executeTasks(report);
    }

    function _taskHash(bytes32 reportHash, uint256[] memory ids, uint256[] memory amounts) internal pure returns (bytes32) {
        return keccak256(abi.encode(reportHash, ids, amounts));
    }

    function _depositsFrom(Vm.Log[] memory logs) internal view returns (Deposit[] memory out) {
        uint256 n;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(depositContractEth2) && logs[i].topics[0] == DEPOSIT_EVENT) n++;
        }
        out = new Deposit[](n);
        n = 0;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(depositContractEth2) || logs[i].topics[0] != DEPOSIT_EVENT) continue;
            (bytes memory pk, bytes memory wc, bytes memory amountLe, bytes memory sig,) =
                abi.decode(logs[i].data, (bytes, bytes, bytes, bytes, bytes));
            out[n++] = Deposit(pk, wc, _leGweiToWei(amountLe), sig);
        }
    }

    function _leGweiToWei(bytes memory le) internal pure returns (uint256 gwei_) {
        for (uint256 i = 0; i < le.length; i++) {
            gwei_ |= uint256(uint8(le[i])) << (8 * i);
        }
        gwei_ *= 1 gwei;
    }

    function _fundings(bytes[] memory pks, uint256[] memory amounts)
        internal
        pure
        returns (IStakingManager.ValidatorFunding[] memory f)
    {
        f = new IStakingManager.ValidatorFunding[](pks.length);
        for (uint256 i = 0; i < pks.length; i++) {
            f[i] = IStakingManager.ValidatorFunding({publicKey: pks[i], amount: amounts[i]});
        }
    }
}

contract ValidatorFundingTasksTest is ValidatorFundingFixture {
    function setUp() public {
        _setUpFunding();
    }

    /// n linked validators on alternating pod / pod-less nodes, with ids and pubkeys.
    function _validators(uint256 n, uint256 seed)
        internal
        returns (uint256[] memory ids, bytes[] memory pks, address[] memory nodes)
    {
        ids = new uint256[](n);
        pks = new bytes[](n);
        nodes = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            pks[i] = _pubkey(uint256(keccak256(abi.encode(seed, i))));
            ids[i] = _idOf(pks[i]);
            nodes[i] = _newNode(i % 2 == 0);
            _link(pks[i], nodes[i]);
        }
        _sortById(ids, pks, nodes);
    }

    /// Reports carry ids in strictly ascending order; keep pubkeys and nodes aligned.
    function _sortById(uint256[] memory ids, bytes[] memory pks, address[] memory nodes) internal pure {
        for (uint256 i = 1; i < ids.length; i++) {
            for (uint256 j = i; j > 0 && ids[j - 1] > ids[j]; j--) {
                (ids[j - 1], ids[j]) = (ids[j], ids[j - 1]);
                (pks[j - 1], pks[j]) = (pks[j], pks[j - 1]);
                (nodes[j - 1], nodes[j]) = (nodes[j], nodes[j - 1]);
            }
        }
    }

    function _filled(uint256 n, uint256 value) internal pure returns (uint256[] memory a) {
        a = new uint256[](n);
        for (uint256 i = 0; i < n; i++) a[i] = value;
    }

    //--------------------------------------------------------------------------------------
    // Task lifecycle
    //--------------------------------------------------------------------------------------

    function test_taskLifecycle_executeOnce() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(2, 1);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 31 ether;
        amounts[1] = 2048 ether;
        _fundLp(5000 ether);

        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        bytes32 taskHash = _taskHash(reportHash, ids, amounts);

        uint256 depositBefore = address(depositContractEth2).balance;
        vm.prank(alice);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(address(depositContractEth2).balance - depositBefore, 2079 ether);
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(taskHash);
        assertTrue(completed && exists);

        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskAlreadyCompleted.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(address(depositContractEth2).balance - depositBefore, 2079 ether);
    }

    function test_taskLifecycle_invalidateBlocksExecution() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 2);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        vm.prank(alice);
        etherFiAdminInstance.invalidateValidatorApprovalTask(reportHash, ids, amounts);

        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);

        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.invalidateValidatorApprovalTask(reportHash, ids, amounts);
    }

    /// Any change to the amounts or ids (value, order, subset) misses the task.
    function testFuzz_executeWithTamperedAmountsFails(uint256 which, uint256 delta, uint8 mode) public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(3, 3);
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 31 ether;
        amounts[1] = 100 ether;
        amounts[2] = 1 ether;
        _fundLp(1000 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        which = bound(which, 0, 2);
        uint256[] memory badIds = ids;
        uint256[] memory badAmounts = new uint256[](3);
        bytes[] memory badPks = pks;
        for (uint256 i = 0; i < 3; i++) badAmounts[i] = amounts[i];
        mode = uint8(bound(mode, 0, 2));
        if (mode == 0) {
            badAmounts[which] = bound(delta, 1 ether, 2048 ether) / 1 gwei * 1 gwei;
            vm.assume(badAmounts[which] != amounts[which]);
        } else if (mode == 1) {
            // swap two entries: same multiset, different order
            uint256 j = (which + 1) % 3;
            badIds = new uint256[](3);
            badPks = new bytes[](3);
            for (uint256 i = 0; i < 3; i++) (badIds[i], badPks[i]) = (ids[i], pks[i]);
            (badIds[which], badIds[j]) = (badIds[j], badIds[which]);
            (badPks[which], badPks[j]) = (badPks[j], badPks[which]);
            (badAmounts[which], badAmounts[j]) = (badAmounts[j], badAmounts[which]);
            vm.assume(badAmounts[which] != badAmounts[j]);
        } else {
            badIds = new uint256[](2);
            badAmounts = new uint256[](2);
            badPks = new bytes[](2);
            for (uint256 i = 0; i < 2; i++) (badIds[i], badAmounts[i], badPks[i]) = (ids[i], amounts[i], pks[i]);
        }
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, badIds, badAmounts, badPks);
    }

    function testFuzz_wrongPubkeyRejected(uint256 seed) public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(2, 4);
        uint256[] memory amounts = _filled(2, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        bytes[] memory bad = new bytes[](2);
        bad[0] = pks[0];
        bad[1] = _pubkey(seed);
        vm.assume(keccak256(bad[1]) != keccak256(pks[1]));
        // A linked pubkey that hashes to another id is rejected the same way.
        if (seed % 2 == 0) _link(bad[1], _newNode(true));
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.PubkeyDoesNotMatchValidatorId.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, bad);
    }

    function test_executeLengthMismatchReverts() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(2, 5);
        uint256[] memory amounts = _filled(2, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        bytes[] memory shortPks = new bytes[](1);
        shortPks[0] = pks[0];
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.InvalidArrayLengths.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, shortPks);
    }

    function test_unlinkedPubkeyKeepsTaskOpen() public {
        bytes[] memory pks = new bytes[](1);
        pks[0] = _pubkey(6);
        uint256[] memory ids = new uint256[](1);
        ids[0] = _idOf(pks[0]);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        uint256 lpBefore = liquidityPoolInstance.totalValueInLp();

        vm.prank(alice);
        vm.expectRevert(IStakingManager.UnlinkedPubkey.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(_taskHash(reportHash, ids, amounts));
        assertTrue(exists && !completed);
        assertEq(liquidityPoolInstance.totalValueInLp(), lpBefore);
    }

    function test_partialFailureMidBatchIsAtomic() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(3, 7);
        // Replace the middle validator with one that is not linked yet.
        pks[1] = _pubkey(777);
        ids[1] = _idOf(pks[1]);
        uint256[] memory amounts = _filled(3, 31 ether);
        _fundLp(200 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        uint256 depositBefore = address(depositContractEth2).balance;
        uint256 lpBefore = liquidityPoolInstance.totalValueInLp();

        vm.prank(alice);
        vm.expectRevert(IStakingManager.UnlinkedPubkey.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(address(depositContractEth2).balance, depositBefore);
        assertEq(liquidityPoolInstance.totalValueInLp(), lpBefore);

        // Once linked, the same task runs.
        _link(pks[1], _newNode(false));
        vm.prank(alice);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(address(depositContractEth2).balance - depositBefore, 93 ether);
    }

    function test_executeAndInvalidateAccessControl() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 8);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        vm.prank(chad);
        vm.expectRevert(RoleRegistry.OnlyOracleOperations.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        vm.prank(chad);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        etherFiAdminInstance.invalidateValidatorApprovalTask(reportHash, ids, amounts);
    }

    function test_taskStaysExecutableAcrossLaterReports() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 9);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        _publishAndExecute(_emptyOracleReport());
        _publishAndExecute(_emptyOracleReport());

        vm.prank(alice);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
    }

    /// A report that names a validator twice is rejected, even when each copy lands in its own batch.
    function test_duplicateIdRejectedEvenAcrossBatches() public {
        vm.prank(alice);
        etherFiAdminInstance.setValidatorTaskBatchSize(1);
        (uint256[] memory ids1,,) = _validators(1, 10);
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (ids1[0], ids1[0]);
        _expectReportRejected(_fundingReport(ids, _filled(2, 31 ether)), "EtherFiAdmin: validator ids not strictly ascending");
    }

    function test_descendingIdsRejected() public {
        (uint256[] memory ids,,) = _validators(2, 11);
        (ids[0], ids[1]) = (ids[1], ids[0]);
        _expectReportRejected(_fundingReport(ids, _filled(2, 31 ether)), "EtherFiAdmin: validator ids not strictly ascending");
    }

    function _expectReportRejected(IEtherFiOracle.OracleReport memory report, string memory reason) internal {
        _publish(report);
        uint32 handledBefore = etherFiAdminInstance.lastHandledReportRefSlot();
        vm.expectRevert(abi.encodeWithSelector(EtherFiAdmin.ReportValidationFailed.selector, reason));
        etherFiAdminInstance.executeTasks(report);
        assertEq(etherFiAdminInstance.lastHandledReportRefSlot(), handledBefore);
    }

    function test_invalidFundingRevertsWholeReport() public {
        (uint256[] memory ids,,) = _validators(1, 12);
        IEtherFiOracle.OracleReport memory report = _fundingReport(ids, _filled(1, 31 ether + 1));
        report.accruedRewards = 1 ether;
        _publish(report);
        uint256 pooledBefore = liquidityPoolInstance.getTotalPooledEther();
        vm.expectRevert(
            abi.encodeWithSelector(EtherFiAdmin.ReportValidationFailed.selector, "EtherFiAdmin: invalid validator funding amount")
        );
        etherFiAdminInstance.executeTasks(report);
        assertEq(liquidityPoolInstance.getTotalPooledEther(), pooledBefore);
    }

    /// Batches split by validatorTaskBatchSize; each task hash and Created event binds its slice.
    function testFuzz_batchSplittingBindsAmounts(uint8 n, uint8 batchSize, uint256 seed) public {
        n = uint8(bound(n, 1, 12));
        batchSize = uint8(bound(batchSize, 1, 5));
        vm.prank(alice);
        etherFiAdminInstance.setValidatorTaskBatchSize(batchSize);
        (uint256[] memory ids, bytes[] memory pks,) = _validators(n, seed);
        uint256[] memory amounts = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            amounts[i] = 1 ether + (uint256(keccak256(abi.encode(seed, i))) % 100) * 1 ether;
        }
        _fundLp(20_000 ether);
        IEtherFiOracle.OracleReport memory report = _fundingReport(ids, amounts);
        bytes32 reportHash = _publish(report);

        vm.recordLogs();
        etherFiAdminInstance.executeTasks(report);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 createdTopic = keccak256("ValidatorApprovalTaskCreated(bytes32,bytes32,uint256[],uint256[])");
        uint256 seen;
        for (uint256 l = 0; l < logs.length; l++) {
            if (logs[l].emitter != address(etherFiAdminInstance) || logs[l].topics[0] != createdTopic) continue;
            (uint256[] memory evIds, uint256[] memory evAmounts) = abi.decode(logs[l].data, (uint256[], uint256[]));
            uint256 start = seen * batchSize;
            assertEq(evIds.length, evAmounts.length);
            for (uint256 k = 0; k < evIds.length; k++) {
                assertEq(evIds[k], ids[start + k]);
                assertEq(evAmounts[k], amounts[start + k]);
            }
            assertEq(logs[l].topics[1], _taskHash(reportHash, evIds, evAmounts));
            assertEq(logs[l].topics[2], reportHash);

            bytes[] memory batchPks = new bytes[](evIds.length);
            for (uint256 k = 0; k < evIds.length; k++) batchPks[k] = pks[start + k];
            vm.prank(alice);
            etherFiAdminInstance.executeValidatorApprovalTask(reportHash, evIds, evAmounts, batchPks);
            seen++;
        }
        assertEq(seen, (uint256(n) + batchSize - 1) / batchSize);
    }

    //--------------------------------------------------------------------------------------
    // Report hash
    //--------------------------------------------------------------------------------------

    function testFuzz_reportHashBindsAmounts(uint256 a, uint256 b) public view {
        vm.assume(a != b);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1 << 255;
        uint256[] memory amountsA = _filled(1, a);
        uint256[] memory amountsB = _filled(1, b);
        assertNotEq(
            etherFiOracleInstance.generateReportHash(_fundingReport(ids, amountsA)),
            etherFiOracleInstance.generateReportHash(_fundingReport(ids, amountsB))
        );
    }

    /// Pins chunk2 to keccak256(abi.encode(validatorsToApprove, validatorFundingAmounts)).
    function test_reportHashChunk2Layout() public view {
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (1 << 255, (1 << 255) + 1);
        uint256[] memory amounts = new uint256[](2);
        (amounts[0], amounts[1]) = (31 ether, 1900 ether);
        IEtherFiOracle.OracleReport memory r = _fundingReport(ids, amounts);
        bytes32 chunk1 = keccak256(
            abi.encode(r.consensusVersion, r.refSlotFrom, r.refSlotTo, r.refBlockFrom, r.refBlockTo, r.accruedRewards, r.protocolFees)
        );
        bytes32 chunk2 = keccak256(abi.encode(ids, amounts));
        bytes32 chunk3 = keccak256(abi.encode(r.lastFinalizedWithdrawalRequestId, r.finalizedWithdrawalAmount));
        assertEq(etherFiOracleInstance.generateReportHash(r), keccak256(abi.encode(chunk1, chunk2, chunk3)));
    }

    //--------------------------------------------------------------------------------------
    // LiquidityPool.fundValidators
    //--------------------------------------------------------------------------------------

    function test_fundingAboveTotalValueInLpReverts() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 20);
        uint256[] memory amounts = _filled(1, 50 ether);
        _fundLp(40 ether);
        // The LP holds enough ETH, but not enough of it is accounted as free.
        vm.deal(address(liquidityPoolInstance), address(liquidityPoolInstance).balance + 100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        vm.prank(alice);
        vm.expectRevert(LiquidityPool.InsufficientLiquidity.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        (bool completed,) = etherFiAdminInstance.validatorApprovalTaskStatus(_taskHash(reportHash, ids, amounts));
        assertFalse(completed);
    }

    /// A report that finalizes withdrawals and funds the rest: funding one gwei more than the free
    /// ETH left after finalization reverts, the task stays open and the withdrawal escrow is untouched.
    function test_finalizationAndFundingInOneReport() public {
        if (withdrawRequestNFTInstance.paused()) {
            vm.prank(admin);
            withdrawRequestNFTInstance.unpause();
        }
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 51);
        vm.deal(bob, 100 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 100 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), 40 ether);
        uint256 requestId = liquidityPoolInstance.requestWithdraw(bob, 40 ether);
        vm.stopPrank();

        uint256 freeAfterFinalization = liquidityPoolInstance.totalValueInLp() - 40 ether;
        uint256[] memory amounts = _filled(1, freeAfterFinalization + 1 gwei);
        IEtherFiOracle.OracleReport memory report = _fundingReport(ids, amounts);
        report.lastFinalizedWithdrawalRequestId = uint32(requestId);
        report.finalizedWithdrawalAmount = 40 ether;
        bytes32 reportHash = _publishAndExecute(report);
        assertEq(withdrawRequestNFTInstance.lastFinalizedRequestId(), uint32(requestId));
        assertEq(liquidityPoolInstance.totalValueInLp(), freeAfterFinalization);

        uint256 escrowBefore = address(withdrawRequestNFTInstance).balance;
        assertGe(escrowBefore, 40 ether, "finalized ETH sits in the withdrawal escrow");
        vm.prank(alice);
        vm.expectRevert(LiquidityPool.InsufficientLiquidity.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(address(withdrawRequestNFTInstance).balance, escrowBefore);
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(_taskHash(reportHash, ids, amounts));
        assertTrue(exists && !completed);
    }

    function test_fundingExactlyTotalValueInLp() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 21);
        _fundLp(64 ether);
        uint256 free = liquidityPoolInstance.totalValueInLp();
        uint256[] memory amounts = _filled(1, free);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        vm.prank(alice);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        assertEq(liquidityPoolInstance.totalValueInLp(), 0);
    }

    function test_pausedLpBlocksFundingAndKeepsTaskOpen() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 22);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));

        // Clear the pauser cooldown, which counts from timestamp 0 for a pauser that never paused.
        vm.warp(block.timestamp + 40 days);
        vm.prank(alice);
        liquidityPoolInstance.pauseUntil();
        bytes memory paused = abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, liquidityPoolInstance.pausedUntil());
        vm.prank(alice);
        vm.expectRevert(paused);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(paused);
        liquidityPoolInstance.fundValidators(_fundings(pks, amounts));
        (bool completed,) = etherFiAdminInstance.validatorApprovalTaskStatus(_taskHash(reportHash, ids, amounts));
        assertFalse(completed);

        vm.prank(alice);
        liquidityPoolInstance.unpauseUntil();
        vm.prank(alice);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
    }

    /// Only EtherFiAdmin may call LiquidityPool.fundValidators: an ORACLE_OPERATIONS_ROLE holder
    /// (alice), the owner and an arbitrary address all revert.
    function test_lpFundOnlyEtherFiAdmin() public {
        (, bytes[] memory pks,) = _validators(1, 23);
        _fundLp(100 ether);
        assertTrue(roleRegistryInstance.hasRole(roleRegistryInstance.ORACLE_OPERATIONS_ROLE(), alice));
        address[3] memory callers = [alice, owner, chad];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
            liquidityPoolInstance.fundValidators(_fundings(pks, _filled(1, 31 ether)));
        }
    }

    function test_lpEmptyFundingsIsNoop() public {
        _fundLp(100 ether);
        uint256 inLp = liquidityPoolInstance.totalValueInLp();
        uint256 outLp = liquidityPoolInstance.totalValueOutOfLp();
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(new IStakingManager.ValidatorFunding[](0));
        assertEq(liquidityPoolInstance.totalValueInLp(), inLp);
        assertEq(liquidityPoolInstance.totalValueOutOfLp(), outLp);
    }

    //--------------------------------------------------------------------------------------
    // StakingManager.fundValidators
    //--------------------------------------------------------------------------------------

    /// Credentials come from the linked node: its pod when it has one, else the node itself.
    function testFuzz_depositsLandOnNodeCredentials(uint256 seed, uint256 rawAmount, bool withPod) public {
        bytes[] memory pks = new bytes[](1);
        pks[0] = _pubkey(seed);
        address node = _newNode(withPod);
        _link(pks[0], node);
        uint256 amount = bound(rawAmount, 1 ether, 2048 ether) / 1 gwei * 1 gwei;
        _fundLp(amount);

        vm.recordLogs();
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(_fundings(pks, _filled(1, amount)));
        Deposit[] memory d = _depositsFrom(vm.getRecordedLogs());
        assertEq(d.length, 1);
        assertEq(d[0].pubkey, pks[0]);
        assertEq(d[0].credentials, _expectedCredentials(node));
        assertEq(d[0].amount, amount);
        assertEq(d[0].signature, new bytes(96));
    }

    function test_smRejectsUnlinkedAndBadLengthPubkeys() public {
        _fundLp(100 ether);
        bytes[] memory pks = new bytes[](1);
        pks[0] = _pubkey(30);
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(IStakingManager.UnlinkedPubkey.selector);
        liquidityPoolInstance.fundValidators(_fundings(pks, _filled(1, 31 ether)));

        pks[0] = new bytes(47);
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(IStakingManager.InvalidPubKeyLength.selector);
        liquidityPoolInstance.fundValidators(_fundings(pks, _filled(1, 31 ether)));
    }

    function testFuzz_smAmountRule(uint256 gweiAmount, bool extraWei) public {
        (, bytes[] memory pks,) = _validators(1, 31);
        // Whole-gwei amounts across both bounds, and sometimes one wei more.
        uint256 amount = bound(gweiAmount, 0, 2100 ether / 1 gwei) * 1 gwei + (extraWei ? 1 : 0);
        _fundLp(2101 ether);
        bool legal = amount >= 1 ether && amount <= 2048 ether && amount % 1 gwei == 0;
        vm.prank(address(etherFiAdminInstance));
        if (!legal) vm.expectRevert(IStakingManager.InvalidFundingAmount.selector);
        liquidityPoolInstance.fundValidators(_fundings(pks, _filled(1, amount)));
    }

    function test_smRejectsWrongMsgValue() public {
        (, bytes[] memory pks,) = _validators(1, 32);
        vm.deal(address(liquidityPoolInstance), 100 ether);
        vm.prank(address(liquidityPoolInstance));
        vm.expectRevert(IStakingManager.IncorrectFundingValue.selector);
        stakingManagerInstance.fundValidators{value: 32 ether}(_fundings(pks, _filled(1, 31 ether)));
    }

    function test_smFundingBoundsConstants() public view {
        assertEq(stakingManagerInstance.MAX_VALIDATOR_SIZE_WEI(), 2048 ether);
        assertEq(stakingManagerInstance.MIN_FUNDING_AMOUNT(), 1 ether);
    }

    /// Each deposit emits exactly one validatorConfirmed and one ValidatorFunded with its amount.
    function test_oneValidatorConfirmedAndOneValidatorFundedPerDeposit() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(3, 33);
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (1 ether, 31 ether, 2048 ether);
        _fundLp(3000 ether);
        vm.recordLogs();
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(_fundings(pks, amounts));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 confirmedTopic = keccak256("validatorConfirmed(bytes32,address,address,bytes)");
        bytes32 fundedTopic = keccak256("ValidatorFunded(bytes32,uint256)");
        uint256 confirmed;
        uint256 funded;
        for (uint256 l = 0; l < logs.length; l++) {
            if (logs[l].emitter != address(stakingManagerInstance)) continue;
            if (logs[l].topics[0] == confirmedTopic) {
                assertEq(uint256(logs[l].topics[1]), ids[confirmed]);
                confirmed++;
            } else if (logs[l].topics[0] == fundedTopic) {
                assertEq(uint256(logs[l].topics[1]), ids[funded]);
                assertEq(abi.decode(logs[l].data, (uint256)), amounts[funded]);
                funded++;
            }
        }
        assertEq(confirmed, 3);
        assertEq(funded, 3);
    }

    //--------------------------------------------------------------------------------------
    // Upgrade transition
    //--------------------------------------------------------------------------------------

    /// A task stored under the old hash (reportHash, ids) can't be reached with the new hash.
    function test_preUpgradeTaskIsUnreachable() public {
        (uint256[] memory ids, bytes[] memory pks,) = _validators(1, 40);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_emptyOracleReport());

        bytes32 oldTaskHash = keccak256(abi.encode(reportHash, ids));
        bytes32 slot = keccak256(abi.encode(oldTaskHash, uint256(211)));
        vm.store(address(etherFiAdminInstance), slot, bytes32(uint256(1) << 8)); // exists = true
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(oldTaskHash);
        assertTrue(exists && !completed);

        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pks);
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.invalidateValidatorApprovalTask(reportHash, ids, amounts);
    }

    function _storeLegacyTask(bytes32 reportHash, uint256[] memory ids, bool completed) internal returns (bytes32 legacyHash) {
        legacyHash = keccak256(abi.encode(reportHash, ids));
        uint256 packed = (uint256(1) << 8) | (completed ? 1 : 0); // exists at byte 1, completed at byte 0
        vm.store(address(etherFiAdminInstance), keccak256(abi.encode(legacyHash, uint256(211))), bytes32(packed));
    }

    function test_invalidateLegacyTask_clearsItAndEmits() public {
        (uint256[] memory ids,,) = _validators(2, 42);
        bytes32 reportHash = keccak256("old report");
        bytes32 legacyHash = _storeLegacyTask(reportHash, ids, false);

        vm.expectEmit(address(etherFiAdminInstance));
        emit EtherFiAdmin.ValidatorApprovalTaskInvalidated(legacyHash, reportHash, ids);
        vm.prank(alice);
        etherFiAdminInstance.invalidateLegacyValidatorApprovalTask(reportHash, ids);
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(legacyHash);
        assertFalse(exists || completed);

        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.invalidateLegacyValidatorApprovalTask(reportHash, ids);
    }

    function test_invalidateLegacyTask_rejectsCompletedTask() public {
        (uint256[] memory ids,,) = _validators(1, 43);
        bytes32 reportHash = keccak256("old report");
        _storeLegacyTask(reportHash, ids, true);
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskAlreadyCompleted.selector);
        etherFiAdminInstance.invalidateLegacyValidatorApprovalTask(reportHash, ids);
    }

    /// A current-format task is stored under a hash that includes the amounts, so the legacy
    /// path can't reach it.
    function test_invalidateLegacyTask_cannotReachCurrentFormatTask() public {
        (uint256[] memory ids,,) = _validators(1, 44);
        uint256[] memory amounts = _filled(1, 31 ether);
        _fundLp(100 ether);
        bytes32 reportHash = _publishAndExecute(_fundingReport(ids, amounts));
        vm.prank(alice);
        vm.expectRevert(EtherFiAdmin.TaskDoesNotExist.selector);
        etherFiAdminInstance.invalidateLegacyValidatorApprovalTask(reportHash, ids);
        (, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(_taskHash(reportHash, ids, amounts));
        assertTrue(exists);
    }

    function test_invalidateLegacyTask_onlyOperatingMultisig() public {
        (uint256[] memory ids,,) = _validators(1, 45);
        bytes32 reportHash = keccak256("old report");
        _storeLegacyTask(reportHash, ids, false);
        vm.prank(makeAddr("notTheMultisig"));
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        etherFiAdminInstance.invalidateLegacyValidatorApprovalTask(reportHash, ids);
    }

    /// The upgrade calls initializeValidatorFunding; it reverts while a published report waits
    /// for executeTasks, succeeds once it is handled, and runs only once.
    function test_initializeValidatorFunding_blocksWhileReportInFlight() public {
        address upgrader = roleRegistryInstance.owner();
        IEtherFiOracle.OracleReport memory report = _emptyOracleReport();
        _publish(report);

        vm.prank(upgrader);
        vm.expectRevert(EtherFiAdmin.ReportInFlight.selector);
        etherFiAdminInstance.initializeValidatorFunding();

        etherFiAdminInstance.executeTasks(report);
        vm.prank(makeAddr("notTheUpgradeTimelock"));
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        etherFiAdminInstance.initializeValidatorFunding();

        vm.prank(upgrader);
        etherFiAdminInstance.initializeValidatorFunding();
        vm.prank(upgrader);
        vm.expectRevert("Initializable: contract is already initialized");
        etherFiAdminInstance.initializeValidatorFunding();
    }

    /// The oracle's upgrade hook bumps the consensus version once, for the upgrade timelock only.
    function test_oracleInitializeValidatorFunding_bumpsVersionOnce() public {
        address upgrader = roleRegistryInstance.owner();
        uint32 version = etherFiOracleInstance.consensusVersion();
        vm.prank(makeAddr("notTheUpgradeTimelock"));
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        etherFiOracleInstance.initializeValidatorFunding();

        vm.expectEmit(address(etherFiOracleInstance));
        emit EtherFiOracle.ConsensusVersionUpdated(version + 1);
        vm.prank(upgrader);
        etherFiOracleInstance.initializeValidatorFunding();
        assertEq(etherFiOracleInstance.consensusVersion(), version + 1);

        vm.prank(upgrader);
        vm.expectRevert("Initializable: contract is already initialized");
        etherFiOracleInstance.initializeValidatorFunding();
    }

    /// The cap is 0 right after the upgrade: empty reports pass, any funding fails the report.
    function test_capZeroAfterUpgradeBlocksFundingButNotEmptyReports() public {
        vm.prank(alice);
        etherFiAdminInstance.updateMaxValidatorFundingAmountPerDay(0);
        _publishAndExecute(_emptyOracleReport());

        (uint256[] memory ids,,) = _validators(1, 41);
        IEtherFiOracle.OracleReport memory report = _fundingReport(ids, _filled(1, 1 ether));
        _publish(report);
        vm.expectRevert(
            abi.encodeWithSelector(EtherFiAdmin.ReportValidationFailed.selector, "EtherFiAdmin: validator funding exceeds max per day")
        );
        etherFiAdminInstance.executeTasks(report);
    }
}
