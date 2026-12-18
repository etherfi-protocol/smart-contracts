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

interface ILinker {
    function linkPubkeyToNode(bytes calldata pubkey, address nodeAddress, uint256 legacyId) external;
}

contract HandlerNodeStub {
    address public immutable pod;

    constructor(address _pod) {
        pod = _pod;
    }

    function getEigenPod() external view returns (address) {
        return pod;
    }
}

/// Drives the whole funding surface in random order: LP deposits, oracle reports with random
/// ids and amounts (valid and invalid), task execution (honest and tampered), invalidation,
/// linking new pubkeys, the direct ORACLE_OPERATIONS_ROLE path, pause, cap and batch-size changes.
/// Every check that must hold is recorded as a ghost flag the invariant test reads.
contract ValidatorFundingHandler is Test {
    bytes32 internal constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");
    bytes32 internal constant PAUSABLE_UNTIL_SLOT = 0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2;

    EtherFiAdmin internal immutable admin;
    EtherFiOracle internal immutable oracle;
    LiquidityPool internal immutable lp;
    address internal immutable nodesManager;
    address internal immutable stakingManager;
    address internal immutable depositContract;
    address internal immutable operator; // committee member, oracle ops, timelock, multisig, guardian
    uint32 internal immutable genesis;

    bytes[] internal linkedPks;
    bytes[] internal unlinkedPks;
    mapping(bytes32 => address) internal nodeOfPk;
    uint256 internal nextLegacyId = 5_000_000;

    struct Task {
        bytes32 reportHash;
        uint256[] ids;
        uint256[] amounts;
        bytes[] pks;
        bool done;
        bool invalidated;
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
    bool public lpBalanceMismatch;
    bool public depositDeltaMismatch;
    bool public foreignDeposit;
    bool public doubleExecution;
    bool public capViolated;
    bool public validityMismatch;
    bool public taskAmountsDiffer;
    bool public unexpectedFailure;

    // coverage counters
    uint256 public reportsAccepted;
    uint256 public reportsRejected;
    uint256 public tasksExecuted;
    uint256 public tamperedRejected;
    uint256 public directFunded;

    struct Deps {
        EtherFiAdmin admin;
        EtherFiOracle oracle;
        LiquidityPool lp;
        address nodesManager;
        address stakingManager;
        address depositContract;
        address operator;
        uint32 genesis;
    }

    constructor(Deps memory d, bytes[] memory _linked, address[] memory _nodes, bytes[] memory _unlinked) {
        admin = d.admin;
        oracle = d.oracle;
        lp = d.lp;
        nodesManager = d.nodesManager;
        stakingManager = d.stakingManager;
        depositContract = d.depositContract;
        operator = d.operator;
        genesis = d.genesis;
        for (uint256 i = 0; i < _linked.length; i++) {
            linkedPks.push(_linked[i]);
            nodeOfPk[keccak256(_linked[i])] = _nodes[i];
        }
        for (uint256 i = 0; i < _unlinked.length; i++) unlinkedPks.push(_unlinked[i]);
        depositContractStart = d.depositContract.balance;
        // validatorTaskBatchSize is internal: uint16 at slot 212, offset 0.
        batchSize = uint256(vm.load(address(d.admin), bytes32(uint256(212)))) & type(uint16).max;
    }

    //--------------------------------------------------------------------------------------
    // Actions
    //--------------------------------------------------------------------------------------

    function depositToLp(uint256 amount) external {
        amount = bound(amount, 1 ether, 5000 ether);
        address user = address(0xBEEF);
        vm.deal(user, amount);
        vm.prank(user);
        try lp.deposit{value: amount}() {} catch {
            if (!_paused()) unexpectedFailure = true;
        }
    }

    function publishReport(uint256 seed, uint8 n) external {
        n = uint8(bound(n, 0, 6));
        (uint256[] memory ids, uint256[] memory amounts, bytes[] memory pks) = _randomEntries(seed, n);
        IEtherFiOracle.OracleReport memory report = _report(ids, amounts);
        _publish(report);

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
            if (modelOk) validityMismatch = true;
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
        bool tampered = tamper % 8 == 0;
        if (tampered) {
            uint256 k = (tamper >> 4) % amounts.length;
            if ((tamper >> 3) % 2 == 0) {
                amounts[k] = amounts[k] == 2048 ether ? 1 ether : amounts[k] + 1 gwei;
            } else {
                pks = new bytes[](t.pks.length);
                for (uint256 i = 0; i < pks.length; i++) pks[i] = t.pks[i];
                pks[k] = linkedPks[(tamper >> 8) % linkedPks.length];
                if (keccak256(pks[k]) == keccak256(t.pks[k])) tampered = false;
            }
        }

        bool expectOk = !tampered && !t.done && !t.invalidated && !_paused() && _allLinked(t.pks)
            && _sum(t.amounts) <= lp.totalValueInLp();
        (bool ok, uint256 deposited) = _fundAndCheck(
            abi.encodeCall(admin.executeValidatorApprovalTask, (t.reportHash, t.ids, amounts, pks)), address(admin)
        );
        if (ok != expectOk) {
            if (ok) {
                if (tampered) taskAmountsDiffer = true;
                if (t.done) doubleExecution = true;
            }
            unexpectedFailure = true;
        }
        if (!ok) {
            if (tampered) tamperedRejected++;
            return;
        }
        if (deposited != _sum(t.amounts)) taskAmountsDiffer = true;
        completions[taskHash]++;
        if (completions[taskHash] > 1) doubleExecution = true;
        t.done = true;
        tasksExecuted++;
    }

    function invalidateTask(uint256 idx, uint256 seed) external {
        if (tasks.length == 0 || seed % 8 != 0) return;
        Task storage t = tasks[idx % tasks.length];
        vm.prank(operator);
        try admin.invalidateValidatorApprovalTask(t.reportHash, t.ids, t.amounts) {
            if (t.done || t.invalidated) unexpectedFailure = true;
            t.invalidated = true;
        } catch {
            if (!t.done && !t.invalidated) unexpectedFailure = true;
        }
    }

    /// Links a pubkey that was never linked, so tasks naming it can run afterwards.
    function linkPubkey(uint256 seed, bool withPod) external {
        bytes memory pk = unlinkedPks[seed % unlinkedPks.length];
        if (nodeOfPk[keccak256(pk)] != address(0)) return;
        address node = address(new HandlerNodeStub(withPod ? address(uint160(uint256(keccak256(abi.encode(seed))))) : address(0)));
        vm.prank(stakingManager);
        ILinker(nodesManager).linkPubkeyToNode(pk, node, nextLegacyId++);
        nodeOfPk[keccak256(pk)] = node;
        linkedPks.push(pk);
    }

    function directFund(uint256 seed, uint8 n) external {
        n = uint8(bound(n, 1, 4));
        IStakingManager.ValidatorFunding[] memory f = new IStakingManager.ValidatorFunding[](n);
        bytes[] memory pks = new bytes[](n);
        uint256 total;
        bool legal = true;
        for (uint256 i = 0; i < n; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            pks[i] = s % 5 == 0 ? unlinkedPks[s % unlinkedPks.length] : linkedPks[s % linkedPks.length];
            f[i].publicKey = pks[i];
            f[i].amount = _amount(s);
            total += f[i].amount;
            if (f[i].amount < 1 ether || f[i].amount > 2048 ether || f[i].amount % 1 gwei != 0) legal = false;
        }
        bool expectOk = legal && !_paused() && _allLinked(pks) && total <= lp.totalValueInLp();
        (bool ok,) = _fundAndCheck(abi.encodeCall(lp.fundValidators, (f)), address(lp));
        if (ok != expectOk) unexpectedFailure = true;
        if (ok) directFunded++;
    }

    /// Pauses for the minimum duration by writing pausedUntil, as a guardian pause would.
    /// The pauser cooldown counts from timestamp 0 here, so the real pauseUntil can't be used early.
    function togglePause(bool pause) external {
        if (pause) {
            if (_paused()) return;
            vm.store(address(lp), PAUSABLE_UNTIL_SLOT, bytes32(block.timestamp + 8 hours));
        } else {
            if (!_paused()) return;
            vm.prank(operator);
            lp.unpauseUntil();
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

    /// Calls a funding entry point as the operator and checks that ETH moved from the LP to the
    /// deposit contract one for one, that pooled ETH didn't change, and the credentials of every
    /// deposit. Returns whether it succeeded and how much moved.
    function _fundAndCheck(bytes memory data, address target) internal returns (bool ok, uint256 deposited) {
        uint256 pooledBefore = lp.getTotalPooledEther();
        uint256 inBefore = lp.totalValueInLp();
        uint256 outBefore = lp.totalValueOutOfLp();
        uint256 lpBalanceBefore = address(lp).balance;
        uint256 depositBefore = depositContract.balance;

        vm.recordLogs();
        vm.prank(operator);
        (ok,) = target.call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        if (lp.getTotalPooledEther() != pooledBefore) pooledChangedByFunding = true;
        deposited = depositContract.balance - depositBefore;
        if (inBefore - lp.totalValueInLp() != deposited || lp.totalValueOutOfLp() - outBefore != deposited) {
            inOutNotConserved = true;
        }
        if (lpBalanceBefore - address(lp).balance != deposited) lpBalanceMismatch = true;
        if (!ok) {
            if (deposited != 0) depositDeltaMismatch = true;
            return (false, 0);
        }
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

    function _publish(IEtherFiOracle.OracleReport memory report) internal {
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
        oracle.submitReport(report);
        _moveClock(uint256(admin.postReportWaitTimeInSlots()) + 1);
    }

    function _moveClock(uint256 slots) internal {
        vm.roll(block.number + slots);
        vm.warp(genesis + 12 * block.number);
    }

    function _paused() internal view returns (bool) {
        return lp.pausedUntil() >= block.timestamp;
    }

    function _allLinked(bytes[] memory pks) internal view returns (bool) {
        for (uint256 i = 0; i < pks.length; i++) {
            if (nodeOfPk[keccak256(pks[i])] == address(0)) return false;
        }
        return true;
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
        // Mostly sorted ascending as the oracle sends them; sometimes left in random order,
        // which also exercises duplicates.
        if (seed % 10 != 0) _sortById(ids, amounts, pks);
        // A short amounts array now and then.
        if (n > 0 && seed % 23 == 0) {
            uint256[] memory shorter = new uint256[](n - 1);
            for (uint256 i = 0; i + 1 < n; i++) shorter[i] = amounts[i];
            amounts = shorter;
        }
    }

    function _sortById(uint256[] memory ids, uint256[] memory amounts, bytes[] memory pks) internal pure {
        for (uint256 i = 1; i < ids.length; i++) {
            for (uint256 j = i; j > 0 && ids[j - 1] > ids[j]; j--) {
                (ids[j - 1], ids[j]) = (ids[j], ids[j - 1]);
                (amounts[j - 1], amounts[j]) = (amounts[j], amounts[j - 1]);
                (pks[j - 1], pks[j]) = (pks[j], pks[j - 1]);
            }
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
            if (i > 0 && ids[i] <= ids[i - 1]) return false;
            if (amounts[i] < 1 ether || amounts[i] > 2048 ether || amounts[i] % 1 gwei != 0) return false;
            total += amounts[i];
        }
        return total <= ((cap + 1) * elapsed - 1) / 1 days;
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
