// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.27;

import "@tests/ValidatorFundingTasks.t.sol";
import "./handlers/ValidatorFundingHandler.sol";

/// @notice Stateful invariant suite for validator funding: oracle reports with per-validator
///         amounts, approval tasks, LiquidityPool.fundValidators and StakingManager.fundValidators.
///
///         The handler mixes valid and invalid reports, honest and tampered task execution,
///         invalidation, the direct oracle-ops path, pause, cap changes and batch-size changes.
///         Six pubkeys are linked (three to nodes with a pod, three pod-less) and two hash-valid
///         pubkeys are never linked.
///
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 60
/// forge-config: default.invariant.fail-on-revert = false
contract ValidatorFundingInvariantTest is ValidatorFundingFixture {
    ValidatorFundingHandler internal handler;

    function setUp() public {
        _setUpFunding();

        bytes[] memory linked = new bytes[](6);
        address[] memory nodes = new address[](6);
        for (uint256 i = 0; i < 6; i++) {
            linked[i] = _pubkey(1000 + i);
            nodes[i] = _newNode(i % 2 == 0);
            _link(linked[i], nodes[i]);
        }
        bytes[] memory unlinked = new bytes[](2);
        unlinked[0] = _pubkey(2000);
        unlinked[1] = _pubkey(2001);
        _fundLp(10_000 ether);
        // Handle one report first: unpublishReport underflows on a report whose refSlotFrom is 0,
        // and the handler unpublishes every rejected report so the oracle can move on.
        _publishAndExecute(_emptyOracleReport());

        handler = new ValidatorFundingHandler(
            etherFiAdminInstance,
            etherFiOracleInstance,
            liquidityPoolInstance,
            IEtherFiNodesManager(address(managerInstance)),
            address(depositContractEth2),
            alice,
            genesisSlotTimestamp,
            linked,
            nodes,
            unlinked
        );
        targetContract(address(handler));
        bytes4[] memory sel = new bytes4[](8);
        sel[0] = handler.depositToLp.selector;
        sel[1] = handler.publishReport.selector;
        sel[2] = handler.executeTask.selector;
        sel[3] = handler.invalidateTask.selector;
        sel[4] = handler.directFund.selector;
        sel[5] = handler.togglePause.selector;
        sel[6] = handler.setCap.selector;
        sel[7] = handler.setBatchSize.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sel}));
    }

    function invariant_fundingConservesPooledEth() public view {
        assertFalse(handler.pooledChangedByFunding(), "funding changed pooled ETH");
        assertFalse(handler.inOutNotConserved(), "funding changed totalValueInLp + totalValueOutOfLp");
    }

    function invariant_depositContractGainsExactlyFundedAmounts() public view {
        assertFalse(handler.depositDeltaMismatch(), "deposit contract delta differs from the deposits made");
        assertEq(address(depositContractEth2).balance - handler.depositContractStart(), handler.ghostFunded());
    }

    function invariant_depositsOnlyToLinkedCredentials() public view {
        assertFalse(handler.foreignDeposit(), "ETH reached a pubkey or credentials not linked to an ether.fi node");
    }

    function invariant_taskExecutesAtMostOnce() public view {
        assertFalse(handler.doubleExecution(), "a task executed twice");
        assertFalse(handler.taskAmountsDiffer(), "a task moved amounts other than the ones it committed to");
    }

    function invariant_fundingWithinCapAllowance() public view {
        assertFalse(handler.capViolated(), "an accepted report funds more than the cap allows");
    }

    function invariant_reportValidityMatchesModel() public view {
        assertFalse(handler.validityMismatch(), "report acceptance differs from the reference model");
    }

    function afterInvariant() external view {
        console2.log("reports accepted", handler.reportsAccepted());
        console2.log("reports rejected", handler.reportsRejected());
        console2.log("tasks executed", handler.tasksExecuted());
        console2.log("tampered rejected", handler.tamperedRejected());
        console2.log("direct fundings", handler.directFunded());
    }
}
