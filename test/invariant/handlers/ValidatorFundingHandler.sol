// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import "@etherfi/oracle/EtherFiAdmin.sol";
import "@etherfi/oracle/EtherFiOracle.sol";
import "@etherfi/core/LiquidityPool.sol";
import "@etherfi/staking/interfaces/IStakingManager.sol";
import "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";

interface IFundingNode {
    function pod() external view returns (address);
}

/// Drives the whole funding surface in random order: LP deposits, oracle reports with random
/// ids and amounts (valid and invalid), task execution (honest and tampered), invalidation,
/// the direct ORACLE_OPERATIONS_ROLE path, pause, cap and batch-size changes.
/// Every check that must hold is recorded as a ghost flag the invariant test reads.
contract ValidatorFundingHandler is Test {
    bytes32 internal constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");

    EtherFiAdmin internal immutable admin;
    EtherFiOracle internal immutable oracle;
    LiquidityPool internal immutable lp;
    IEtherFiNodesManager internal immutable nodesManager;
    address internal immutable depositContract;
    address internal immutable operator; // committee member, oracle ops, timelock, multisig, guardian
    uint32 internal immutable genesis;

    bytes[] internal linkedPks;
    bytes[] internal unlinkedPks;
    mapping(bytes32 => address) internal nodeOfPk;

    struct Task {
        bytes32 reportHash;
        uint256[] ids;
        uint256[] amounts;
        bytes[] pks;
        bool done;
    }

    Task[] internal tasks;
    uint256 internal batchSize;
    mapping(bytes32 => uint256) public completions;

    // ghost accounting
    uint256 public ghostFunded;
    uint256 public depositContractStart;

    // failure flags: any true breaks an invariant
    bool public pooledChangedByFunding;
    bool public inOutNotConserved;
    bool public depositDeltaMismatch;
    bool public foreignDeposit;
    bool public doubleExecution;
    bool public capViolated;
    bool public validityMismatch;
    bool public taskAmountsDiffer;

    // coverage counters
    uint256 public reportsAccepted;
    uint256 public reportsRejected;
    uint256 public tasksExecuted;
    uint256 public tamperedRejected;
    uint256 public directFunded;

    constructor(
        EtherFiAdmin _admin,
        EtherFiOracle _oracle,
        LiquidityPool _lp,
        IEtherFiNodesManager _nodesManager,
        address _depositContract,
        address _operator,
        uint32 _genesis,
        bytes[] memory _linked,
        address[] memory _nodes,
        bytes[] memory _unlinked
    ) {
        admin = _admin;
        oracle = _oracle;
        lp = _lp;
        nodesManager = _nodesManager;
        depositContract = _depositContract;
        operator = _operator;
        genesis = _genesis;
        for (uint256 i = 0; i < _linked.length; i++) {
            linkedPks.push(_linked[i]);
            nodeOfPk[keccak256(_linked[i])] = _nodes[i];
        }
        for (uint256 i = 0; i < _unlinked.length; i++) unlinkedPks.push(_unlinked[i]);
        depositContractStart = _depositContract.balance;
        // validatorTaskBatchSize is internal: uint16 at slot 212, offset 0.
        batchSize = uint256(vm.load(address(_admin), bytes32(uint256(212)))) & type(uint16).max;
    }

    //--------------------------------------------------------------------------------------
    // Actions
    //--------------------------------------------------------------------------------------

    function depositToLp(uint256 amount) external {
        amount = bound(amount, 1 ether, 5000 ether);
        address user = address(0xBEEF);
        vm.deal(user, amount);
        vm.prank(user);
        try lp.deposit{value: amount}() {} catch {}
    }

    function publishReport(uint256 seed, uint8 n) external {
        n = uint8(bound(n, 0, 6));
        (uint256[] memory ids, uint256[] memory amounts, bytes[] memory pks) = _randomEntries(seed, n);
        IEtherFiOracle.OracleReport memory report = _report(ids, amounts);
        if (!_publish(report)) return;

        uint256 elapsed = uint256(report.refSlotTo - admin.lastHandledReportRefSlot()) * 12;
        bool modelOk = _modelValid(ids, amounts, elapsed, admin.maxValidatorFundingAmountPerDay());
        bytes32 reportHash = oracle.generateReportHash(report);

        try admin.executeTasks(report) {
            reportsAccepted++;
            if (!modelOk) validityMismatch = true;
            if (_sum(amounts) * 1 days / elapsed > admin.maxValidatorFundingAmountPerDay()) capViolated = true;
            _recordTasks(reportHash, ids, amounts, pks);
        } catch {
            reportsRejected++;
            if (modelOk && !_hasDuplicateBatch(ids, amounts)) validityMismatch = true;
            address[] memory members = new address[](1);
            members[0] = operator;
            vm.prank(operator);
            oracle.unpublishReport(report, members);
        }
    }

    function executeTask(uint256 idx, uint256 tamper) external {
        if (tasks.length == 0) return;
        Task storage t = tasks[idx % tasks.length];
        bytes32 taskHash = keccak256(abi.encode(t.reportHash, t.ids, t.amounts));

        uint256[] memory amounts = _copy(t.amounts);
        bytes[] memory pks = t.pks;
        bool tampered = tamper % 4 == 0;
        if (tampered) {
            uint256 k = tamper % amounts.length;
            if (tamper % 8 == 0) {
                amounts[k] = amounts[k] == 2048 ether ? 1 ether : amounts[k] + 1 gwei;
            } else {
                pks = new bytes[](t.pks.length);
                for (uint256 i = 0; i < pks.length; i++) pks[i] = t.pks[i];
                pks[k] = linkedPks[(tamper >> 8) % linkedPks.length];
                if (keccak256(pks[k]) == keccak256(t.pks[k])) tampered = false;
            }
        }

        (bool ok, uint256 deposited) = _fundAndCheck(abi.encodeCall(admin.executeValidatorApprovalTask, (t.reportHash, t.ids, amounts, pks)), address(admin));
        if (!ok) {
            if (tampered) tamperedRejected++;
            return;
        }
        if (tampered) taskAmountsDiffer = true;
        if (deposited != _sum(t.amounts)) taskAmountsDiffer = true;
        completions[taskHash]++;
        if (completions[taskHash] > 1 || t.done) doubleExecution = true;
        t.done = true;
        tasksExecuted++;
    }

    function invalidateTask(uint256 idx) external {
        if (tasks.length == 0) return;
        Task storage t = tasks[idx % tasks.length];
        vm.prank(operator);
        try admin.invalidateValidatorApprovalTask(t.reportHash, t.ids, t.amounts) {} catch {}
    }

    function directFund(uint256 seed, uint8 n) external {
        n = uint8(bound(n, 1, 4));
        IStakingManager.ValidatorFunding[] memory f = new IStakingManager.ValidatorFunding[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            f[i].publicKey = s % 5 == 0 ? unlinkedPks[s % unlinkedPks.length] : linkedPks[s % linkedPks.length];
            f[i].amount = _amount(s);
        }
        (bool ok,) = _fundAndCheck(abi.encodeCall(lp.fundValidators, (f)), address(lp));
        if (ok) directFunded++;
    }

    function togglePause(bool pause) external {
        if (pause) {
            vm.warp(block.timestamp + 40 days);
            vm.prank(operator);
            try lp.pauseUntil() {} catch {}
        } else {
            vm.prank(operator);
            try lp.unpauseUntil() {} catch {}
        }
    }

    function setCap(uint256 seed) external {
        uint256 pick = seed % 8;
        uint256 cap = pick == 0 ? 0 : pick == 1 ? bound(seed, 1 ether, 100 ether) : pick < 5
            ? bound(seed, 100 ether, 20_000 ether)
            : admin.maxAcceptableValidatorFundingAmountPerDay();
        vm.prank(operator);
        admin.updateMaxValidatorFundingAmountPerDay(cap);
    }

    function setBatchSize(uint256 size) external {
        batchSize = bound(size, 1, 5);
        vm.prank(operator);
        admin.setValidatorTaskBatchSize(uint16(batchSize));
    }

    //--------------------------------------------------------------------------------------
    // Internals
    //--------------------------------------------------------------------------------------

    /// Calls a funding entry point as the operator and checks conservation, the deposit-contract
    /// delta and the credentials of every deposit. Returns whether it succeeded and how much moved.
    function _fundAndCheck(bytes memory data, address target) internal returns (bool ok, uint256 deposited) {
        uint256 pooledBefore = lp.getTotalPooledEther();
        uint256 inPlusOutBefore = uint256(lp.totalValueInLp()) + uint256(lp.totalValueOutOfLp());
        uint256 depositBefore = depositContract.balance;

        vm.recordLogs();
        vm.prank(operator);
        (ok,) = target.call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        if (lp.getTotalPooledEther() != pooledBefore) pooledChangedByFunding = true;
        if (uint256(lp.totalValueInLp()) + uint256(lp.totalValueOutOfLp()) != inPlusOutBefore) inOutNotConserved = true;
        if (!ok) {
            if (depositContract.balance != depositBefore) depositDeltaMismatch = true;
            return (false, 0);
        }
        deposited = depositContract.balance - depositBefore;
        ghostFunded += deposited;

        uint256 fromEvents;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != depositContract || logs[i].topics[0] != DEPOSIT_EVENT) continue;
            (bytes memory pk, bytes memory wc, bytes memory amountLe,,) =
                abi.decode(logs[i].data, (bytes, bytes, bytes, bytes, bytes));
            fromEvents += _leGweiToWei(amountLe);
            address node = nodeOfPk[keccak256(pk)];
            if (node == address(0)) {
                foreignDeposit = true;
                continue;
            }
            address pod = IFundingNode(node).pod();
            bytes memory expected = abi.encodePacked(bytes1(0x02), bytes11(0), pod == address(0) ? node : pod);
            if (keccak256(wc) != keccak256(expected)) foreignDeposit = true;
        }
        if (fromEvents != deposited) depositDeltaMismatch = true;
    }

    function _publish(IEtherFiOracle.OracleReport memory report) internal returns (bool) {
        _moveClock(1024);
        (uint32 slotFrom, uint32 slotTo, uint32 blockFrom) = oracle.blockStampForNextReport();
        report.refSlotFrom = slotFrom;
        report.refSlotTo = slotTo;
        report.refBlockFrom = blockFrom;
        report.refBlockTo = slotTo;
        uint32 currentEpoch = oracle.computeSlotAtTimestamp(block.timestamp) / 32;
        uint32 reportEpoch = slotTo / 32 + 3;
        if (currentEpoch < reportEpoch) _moveClock(32 * (reportEpoch - currentEpoch));
        vm.prank(operator);
        try oracle.submitReport(report) {} catch {
            return false;
        }
        _moveClock(uint256(admin.postReportWaitTimeInSlots()) + 1);
        return true;
    }

    function _moveClock(uint256 slots) internal {
        vm.roll(block.number + slots);
        vm.warp(genesis + 12 * block.number);
    }

    function _randomEntries(uint256 seed, uint256 n)
        internal
        view
        returns (uint256[] memory ids, uint256[] memory amounts, bytes[] memory pks)
    {
        ids = new uint256[](n);
        amounts = new uint256[](n);
        pks = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            pks[i] = s % 7 == 0 ? unlinkedPks[s % unlinkedPks.length] : linkedPks[s % linkedPks.length];
            ids[i] = s % 29 == 0 ? (s >> 160) % 200_000 : uint256(sha256(abi.encodePacked(pks[i], bytes16(0))));
            amounts[i] = _amount(s >> 16);
        }
        // A short amounts array now and then.
        if (n > 0 && seed % 23 == 0) {
            uint256[] memory shorter = new uint256[](n - 1);
            for (uint256 i = 0; i + 1 < n; i++) shorter[i] = amounts[i];
            amounts = shorter;
        }
    }

    function _amount(uint256 s) internal pure returns (uint256) {
        uint256 pick = s % 40;
        if (pick == 0) return 1 ether - 1 gwei;
        if (pick == 1) return 2048 ether + 1 gwei;
        if (pick == 2) return 31 ether + 1;
        if (pick == 3) return 1 ether;
        if (pick == 4) return 2048 ether;
        return 1 ether + ((s >> 8) % 200) * 1 ether + ((s >> 40) % 1e9) * 1 gwei;
    }

    function _modelValid(uint256[] memory ids, uint256[] memory amounts, uint256 elapsed, uint256 cap)
        internal
        pure
        returns (bool)
    {
        if (ids.length != amounts.length) return false;
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] < 2 ** 128) return false;
            if (amounts[i] < 1 ether || amounts[i] > 2048 ether || amounts[i] % 1 gwei != 0) return false;
            total += amounts[i];
        }
        return total <= ((cap + 1) * elapsed - 1) / 1 days;
    }

    /// Mirrors EtherFiAdmin's batching: two identical batches collide on the task hash.
    function _hasDuplicateBatch(uint256[] memory ids, uint256[] memory amounts) internal view returns (bool) {
        uint256 size = batchSize;
        uint256 batches = (ids.length + size - 1) / size;
        for (uint256 a = 0; a < batches; a++) {
            for (uint256 b = a + 1; b < batches; b++) {
                if (_batchHash(ids, amounts, a, size) == _batchHash(ids, amounts, b, size)) return true;
            }
        }
        return false;
    }

    function _batchHash(uint256[] memory ids, uint256[] memory amounts, uint256 batch, uint256 size)
        internal
        pure
        returns (bytes32)
    {
        uint256 start = batch * size;
        uint256 end = start + size > ids.length ? ids.length : start + size;
        uint256[] memory i_ = new uint256[](end - start);
        uint256[] memory a_ = new uint256[](end - start);
        for (uint256 j = start; j < end; j++) (i_[j - start], a_[j - start]) = (ids[j], amounts[j]);
        return keccak256(abi.encode(i_, a_));
    }

    function _recordTasks(bytes32 reportHash, uint256[] memory ids, uint256[] memory amounts, bytes[] memory pks)
        internal
    {
        uint256 size = batchSize;
        for (uint256 start = 0; start < ids.length; start += size) {
            uint256 end = start + size > ids.length ? ids.length : start + size;
            Task storage t = tasks.push();
            t.reportHash = reportHash;
            for (uint256 j = start; j < end; j++) {
                t.ids.push(ids[j]);
                t.amounts.push(amounts[j]);
                t.pks.push(pks[j]);
            }
        }
    }

    function _report(uint256[] memory ids, uint256[] memory amounts)
        internal
        view
        returns (IEtherFiOracle.OracleReport memory r)
    {
        r.consensusVersion = oracle.consensusVersion();
        r.validatorsToApprove = ids;
        r.validatorFundingAmounts = amounts;
    }

    function _sum(uint256[] memory a) internal pure returns (uint256 s) {
        for (uint256 i = 0; i < a.length; i++) s += a[i];
    }

    function _copy(uint256[] storage a) internal view returns (uint256[] memory c) {
        c = new uint256[](a.length);
        for (uint256 i = 0; i < a.length; i++) c[i] = a[i];
    }

    function _leGweiToWei(bytes memory le) internal pure returns (uint256 v) {
        for (uint256 i = 0; i < le.length; i++) v |= uint256(uint8(le[i])) << (8 * i);
        v *= 1 gwei;
    }

    function taskCount() external view returns (uint256) {
        return tasks.length;
    }
}
