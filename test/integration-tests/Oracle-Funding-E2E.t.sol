// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/integration-tests/PodLess-Validator-Flows.t.sol";

/// @notice End to end on a mainnet fork: validators get their 1 ETH leg, the oracle committee
///         reaches consensus on a report that names each validator and the wei to send it,
///         EtherFiAdmin turns the report into an approval task, and the executor funds it.
///         Checks that exactly the reported amount leaves the LP and reaches the deposit
///         contract, for any amount the contracts allow and for a report that spends all of
///         the LP's free ETH.
contract OracleFundingE2ETest is PodLessValidatorFlowsIntegrationTest {
    address constant DEPOSIT_CONTRACT = 0x00000000219ab540356cBB839Cbe05303d7705Fa;
    bytes32 constant DEPOSIT_EVENT = keccak256("DepositEvent(bytes,bytes,bytes,bytes,bytes)");

    struct Validator {
        bytes pubkey;
        address node;
        bytes credentials;
    }

    struct Balances {
        uint256 lpEth;
        uint256 inLp;
        uint256 outOfLp;
        uint256 pooled;
        uint256 depositContractEth;
        uint256 ethPerShare;
    }

    uint256 private spawnerNonce;

    // ------------------------------------------------------------------ helpers

    /// @dev A validator through its 1 ETH creation leg only, ready for the oracle to fund.
    function _oneEthValidator(bool createEigenPod) internal returns (Validator memory v) {
        address spawner = vm.addr(uint256(keccak256(abi.encode("e2e-spawner", spawnerNonce++))));
        uint256 bidId = _whitelistSpawnerAndBid(spawner);
        vm.prank(OPERATING_TIMELOCK);
        v.node = stakingManagerInstance.instantiateEtherFiNode(createEigenPod);
        IStakingManager.DepositData memory depositData;
        (depositData, v.credentials) = _buildCreationDepositData(v.node);
        _runCreationLeg(spawner, v.node, bidId, depositData);
        v.pubkey = depositData.publicKey;
    }

    function _id(Validator memory v) internal view returns (uint256) {
        return uint256(managerInstance.calculateValidatorPubkeyHash(v.pubkey));
    }

    function _snapshot() internal view returns (Balances memory b) {
        b.lpEth = address(liquidityPoolInstance).balance;
        b.inLp = liquidityPoolInstance.totalValueInLp();
        b.outOfLp = liquidityPoolInstance.totalValueOutOfLp();
        b.pooled = liquidityPoolInstance.getTotalPooledEther();
        b.depositContractEth = DEPOSIT_CONTRACT.balance;
        b.ethPerShare = liquidityPoolInstance.amountForShare(1 ether);
    }

    /// @dev Free ETH the oracle may send to validators. Finalized withdrawals already sit in
    ///      WithdrawRequestNFT / PriorityWithdrawalQueue escrow, so this is all of totalValueInLp,
    ///      rounded down to whole gwei because deposits are denominated in gwei.
    function _freeLpEthGwei() internal view returns (uint256) {
        uint256 free = liquidityPoolInstance.totalValueInLp();
        return free - (free % 1 gwei);
    }

    /// @dev Tops the LP up with a deposit when the fork block holds less free ETH than a test needs.
    function _ensureFreeLpEth(uint256 amount) internal {
        uint256 free = _freeLpEthGwei();
        if (free >= amount) return;
        address depositor = makeAddr("e2e-depositor");
        vm.deal(depositor, amount - free + 1 ether);
        vm.prank(depositor);
        liquidityPoolInstance.deposit{value: amount - free + 1 ether}();
    }

    /// @dev Reports list validator ids strictly ascending; sort the validators and amounts together.
    function _sortById(Validator[] memory vals, uint256[] memory amounts) internal view {
        for (uint256 i = 1; i < vals.length; i++) {
            for (uint256 j = i; j > 0 && _id(vals[j - 1]) > _id(vals[j]); j--) {
                (vals[j - 1], vals[j]) = (vals[j], vals[j - 1]);
                (amounts[j - 1], amounts[j]) = (amounts[j], amounts[j - 1]);
            }
        }
    }

    /// @dev The oracle path: report -> committee consensus -> executeTasks -> executeValidatorApprovalTask.
    function _oracleFunds(Validator[] memory vals, uint256[] memory amounts) internal {
        _sortById(vals, amounts);
        // Report windows of a day keep large fundings under the per-day cap, as in production.
        vm.roll(block.number + 7200);
        vm.warp(block.timestamp + 1 days);
        _warpToReportableSlot();

        uint256[] memory ids = new uint256[](vals.length);
        for (uint256 i = 0; i < vals.length; i++) {
            ids[i] = _id(vals[i]);
        }
        IEtherFiOracle.OracleReport memory report = _buildReport(ids);
        report.validatorFundingAmounts = amounts;
        bytes32 reportHash = _reachConsensus(report);
        _warpPastReportWait();
        assertTrue(etherFiAdminInstance.canExecuteTasks(report), "report passes EtherFiAdmin validation");

        vm.recordLogs();
        vm.prank(ADMIN_EOA);
        etherFiAdminInstance.executeTasks(report);
        Vm.Log[] memory created = vm.getRecordedLogs();

        vm.recordLogs();
        uint256 covered = _executeCreatedTasks(reportHash, created, vals);
        assertEq(covered, vals.length, "the report's tasks cover every validator");
        _assertDeposits(vals, amounts, vm.getRecordedLogs());
    }

    /// @dev Runs every approval task the report created, in report order, as the executor does.
    ///      EtherFiAdmin splits a report into tasks of validatorTaskBatchSize validators each.
    function _executeCreatedTasks(bytes32 reportHash, Vm.Log[] memory logs, Validator[] memory vals)
        internal
        returns (uint256 covered)
    {
        bytes32 createdSig = keccak256("ValidatorApprovalTaskCreated(bytes32,bytes32,uint256[],uint256[])");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(etherFiAdminInstance) || logs[i].topics[0] != createdSig) continue;
            if (logs[i].topics[2] != reportHash) continue;
            (uint256[] memory ids, uint256[] memory amounts) = abi.decode(logs[i].data, (uint256[], uint256[]));
            bytes[] memory pubkeys = new bytes[](ids.length);
            for (uint256 j = 0; j < ids.length; j++) {
                assertEq(ids[j], _id(vals[covered + j]), "tasks follow report order");
                pubkeys[j] = vals[covered + j].pubkey;
            }
            vm.prank(ADMIN_EOA);
            etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pubkeys);
            (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(logs[i].topics[1]);
            assertTrue(exists && completed, "approval task completed");
            covered += ids.length;
        }
    }

    /// @dev One DepositEvent per funding, in order: our pubkey, the node's credentials, the amount.
    function _assertDeposits(Validator[] memory vals, uint256[] memory amounts, Vm.Log[] memory logs) internal pure {
        uint256 n = 0;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != DEPOSIT_CONTRACT || logs[i].topics[0] != DEPOSIT_EVENT) continue;
            (bytes memory pubkey, bytes memory creds, bytes memory amountLe,,) =
                abi.decode(logs[i].data, (bytes, bytes, bytes, bytes, bytes));
            assertLt(n, vals.length, "no extra deposits");
            assertEq(pubkey, vals[n].pubkey, "deposit pubkey");
            assertEq(creds, vals[n].credentials, "deposit lands on the node's credentials");
            assertEq(_gweiFromLittleEndian(amountLe) * 1 gwei, amounts[n], "deposit amount equals the reported amount");
            n++;
        }
        assertEq(n, vals.length, "one deposit per funded validator");
    }

    function _gweiFromLittleEndian(bytes memory le) internal pure returns (uint256 v) {
        for (uint256 i = 0; i < le.length; i++) {
            v |= uint256(uint8(le[i])) << (8 * i);
        }
    }

    /// @dev ETH moved from the LP to the deposit contract, TVL and the eETH rate unchanged.
    function _assertMoved(Balances memory before, uint256 total) internal view {
        Balances memory a = _snapshot();
        assertEq(before.lpEth - a.lpEth, total, "LP ETH balance fell by the funded total");
        assertEq(a.depositContractEth - before.depositContractEth, total, "deposit contract received the funded total");
        assertEq(before.inLp - a.inLp, total, "totalValueInLp fell by the funded total");
        assertEq(a.outOfLp - before.outOfLp, total, "totalValueOutOfLp rose by the funded total");
        assertEq(a.pooled, before.pooled, "total pooled ETH unchanged");
        assertEq(a.ethPerShare, before.ethPerShare, "eETH rate unchanged");
    }

    function _one(Validator memory v) internal pure returns (Validator[] memory arr) {
        arr = new Validator[](1);
        arr[0] = v;
    }

    // ------------------------------------------------------------------ tests

    /// forge-config: default.fuzz.runs = 24
    function testFuzz_oracleFundsAValidatorWithAnyAllowedAmount(uint256 rawAmount, bool withPod) public {
        uint256 amount = bound(rawAmount, 1 ether, 2048 ether);
        amount -= amount % 1 gwei;
        Validator memory v = _oneEthValidator(withPod);
        _ensureFreeLpEth(amount);
        assertGe(_freeLpEthGwei(), amount, "fork LP holds enough free ETH");

        Balances memory before = _snapshot();
        _oracleFunds(_one(v), _toArrayU256(amount));
        _assertMoved(before, amount);
    }

    function test_oracleFundsTheExactBounds() public {
        Validator[] memory vals = new Validator[](2);
        vals[0] = _oneEthValidator(false);
        vals[1] = _oneEthValidator(true);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1 ether;
        amounts[1] = 2048 ether;
        _ensureFreeLpEth(2049 ether);

        Balances memory before = _snapshot();
        _oracleFunds(vals, amounts);
        _assertMoved(before, 2049 ether);
    }

    /// @dev A report longer than validatorTaskBatchSize becomes several tasks; running each
    ///      one funds every validator exactly once with its own amount.
    function test_oracleFundsAReportSplitAcrossTasks() public {
        vm.prank(owner);
        etherFiAdminInstance.setValidatorTaskBatchSize(2);

        Validator[] memory vals = new Validator[](5);
        uint256[] memory amounts = new uint256[](5);
        uint256 total = 0;
        for (uint256 i = 0; i < 5; i++) {
            vals[i] = _oneEthValidator(i % 2 == 0);
            amounts[i] = (i + 1) * 31 ether;
            total += amounts[i];
        }
        _ensureFreeLpEth(total);

        Balances memory before = _snapshot();
        _oracleFunds(vals, amounts);
        _assertMoved(before, total);
    }

    /// @dev Your example: the LP holds 100 ETH of free liquidity, the oracle sends all of it to
    ///      one validator it picks, and the LP is left with only sub-gwei dust.
    function test_lpWith100EthFreeFundsAllOfItToOneValidator() public {
        // The live LP can hold less than 100 ETH free; start well above it so there is an excess to drain.
        _ensureFreeLpEth(200 ether);
        Validator memory chosen = _oneEthValidator(false);

        // Bring the LP down to exactly 100 ETH free (plus sub-gwei dust) by funding other
        // validators through the direct ORACLE_OPERATIONS_ROLE path.
        uint256 excess = _freeLpEthGwei() - 100 ether;
        uint256 k = (excess + 2048 ether - 1) / 2048 ether;
        Validator[] memory sinks = new Validator[](k);
        for (uint256 i = 0; i < k; i++) sinks[i] = _oneEthValidator(true);
        excess = _freeLpEthGwei() - 100 ether; // the sinks' own 1 ETH legs came out of the LP
        IStakingManager.ValidatorFunding[] memory drain = new IStakingManager.ValidatorFunding[](k);
        for (uint256 i = 0; i < k; i++) {
            uint256 share = i == k - 1 ? excess - (excess / k) * (k - 1) : excess / k;
            drain[i] = IStakingManager.ValidatorFunding({publicKey: sinks[i].pubkey, amount: share - (share % 1 gwei)});
        }
        // the gwei rounding above leaves at most k gwei behind; give it to the last sink
        uint256 drained = 0;
        for (uint256 i = 0; i < k; i++) drained += drain[i].amount;
        drain[k - 1].amount += excess - drained;
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(drain);
        assertEq(_freeLpEthGwei(), 100 ether, "LP holds 100 ETH of free liquidity");

        // The automation: the oracle sizes the funding to everything that is free.
        uint256 amount = _freeLpEthGwei();
        Balances memory before = _snapshot();
        _oracleFunds(_one(chosen), _toArrayU256(amount));
        _assertMoved(before, 100 ether);
        assertLt(liquidityPoolInstance.totalValueInLp(), 1 gwei, "only sub-gwei dust left in the LP");
    }

    /// @dev The oracle spends every free wei the deposit contract can take, split across as
    ///      many validators as the 2048 ETH per-deposit bound needs, in one report.
    function test_oracleSweepsAllFreeLpEthAcrossValidatorsInOneReport() public {
        uint256 free = _freeLpEthGwei();
        uint256 k = (free + 2048 ether - 1) / 2048 ether;
        Validator[] memory vals = new Validator[](k);
        for (uint256 i = 0; i < k; i++) vals[i] = _oneEthValidator(i % 2 == 0);

        free = _freeLpEthGwei(); // after the 1 ETH legs
        uint256[] memory amounts = new uint256[](k);
        uint256 total = 0;
        for (uint256 i = 0; i < k; i++) {
            uint256 left = free - total;
            uint256 slots = k - i;
            uint256 amount = (left + slots - 1) / slots; // spread evenly, each at most 2048 ETH
            amount -= amount % 1 gwei;
            if (i == k - 1) amount = left;
            amounts[i] = amount;
            total += amount;
        }
        assertEq(total, free, "report spends all free ETH");

        Balances memory before = _snapshot();
        _oracleFunds(vals, amounts);
        _assertMoved(before, total);
        assertLt(liquidityPoolInstance.totalValueInLp(), 1 gwei, "only sub-gwei dust left in the LP");
    }

    /// @dev A report that asks for more than the LP holds cannot move ETH: the task reverts and
    ///      stays open, and the LP is untouched.
    function test_fundingMoreThanTheLpHoldsReverts() public {
        Validator memory v = _oneEthValidator(false);
        // fund all but 10 ETH elsewhere first, then ask the oracle path for 11 ETH
        Validator memory sink = _oneEthValidator(true);
        _ensureFreeLpEth(11 ether); // so the drain itself is at least 1 ETH
        uint256 drainAmount = _freeLpEthGwei() - 10 ether;
        // Equal gwei-aligned chunks of at most 2047 ETH, so the last one can take the few gwei
        // of rounding remainder and stay under 2048 ETH. With two or more chunks each is over
        // 1023 ETH, so none falls under the 1 ETH minimum.
        uint256 n = (drainAmount + 2047 ether - 1) / 2047 ether;
        IStakingManager.ValidatorFunding[] memory drain = new IStakingManager.ValidatorFunding[](n);
        uint256 share = drainAmount / n;
        share -= share % 1 gwei;
        for (uint256 i = 0; i < n; i++) {
            uint256 a = i == n - 1 ? drainAmount - share * (n - 1) : share;
            drain[i] = IStakingManager.ValidatorFunding({publicKey: sink.pubkey, amount: a});
        }
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(drain);
        assertEq(_freeLpEthGwei(), 10 ether, "LP holds 10 ETH");

        vm.roll(block.number + 7200);
        vm.warp(block.timestamp + 1 days);
        _warpToReportableSlot();
        uint256[] memory ids = _toArrayU256(_id(v));
        uint256[] memory amounts = _toArrayU256(11 ether);
        IEtherFiOracle.OracleReport memory report = _buildReport(ids);
        report.validatorFundingAmounts = amounts;
        bytes32 reportHash = _reachConsensus(report);
        _warpPastReportWait();
        vm.prank(ADMIN_EOA);
        etherFiAdminInstance.executeTasks(report);

        Balances memory before = _snapshot();
        bytes[] memory pubkeys = _toArrayBytes(v.pubkey);
        vm.prank(ADMIN_EOA);
        vm.expectRevert(LiquidityPool.InsufficientLiquidity.selector);
        etherFiAdminInstance.executeValidatorApprovalTask(reportHash, ids, amounts, pubkeys);
        Balances memory after_ = _snapshot();
        assertEq(after_.lpEth, before.lpEth, "LP untouched");
        assertEq(after_.depositContractEth, before.depositContractEth, "nothing deposited");
        (bool completed, bool exists) = etherFiAdminInstance.validatorApprovalTaskStatus(keccak256(abi.encode(reportHash, ids, amounts)));
        assertTrue(exists && !completed, "task stays open for a later retry or invalidation");
    }
}
