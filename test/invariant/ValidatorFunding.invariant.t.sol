// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.27;

import "@tests/ValidatorFundingTasks.t.sol";
import "./handlers/ValidatorFundingHandler.sol";

/// @notice Stateful invariant suite for validator funding: oracle reports with per-validator
///         amounts, approval tasks, LiquidityPool.fundValidators and StakingManager.fundValidators.
///
///         The handler mixes valid and invalid reports, honest and tampered task execution,
///         invalidation, direct oracle-ops calls (which must revert), pause, cap changes and batch-size changes.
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
        bytes[] memory unlinked = new bytes[](3);
        unlinked[0] = _pubkey(2000);
        unlinked[1] = _pubkey(2001);
        unlinked[2] = _pubkey(2002);
        _fundLp(10_000 ether);
        // Handle one report first: unpublishReport underflows on a report whose refSlotFrom is 0,
        // and the handler unpublishes every rejected report so the oracle can move on.
        _publishAndExecute(_emptyOracleReport());

        handler = new ValidatorFundingHandler(
            ValidatorFundingHandler.Deps({
                admin: etherFiAdminInstance,
                oracle: etherFiOracleInstance,
                lp: liquidityPoolInstance,
                nodesManager: address(managerInstance),
                stakingManager: address(stakingManagerInstance),
                depositContract: address(depositContractEth2),
                operator: alice,
                genesis: genesisSlotTimestamp
            }),
            linked,
            nodes,
            unlinked
        );
        targetContract(address(handler));
        bytes4[] memory sel = new bytes4[](9);
        sel[0] = handler.depositToLp.selector;
        sel[1] = handler.publishReport.selector;
        sel[2] = handler.executeTask.selector;
        sel[3] = handler.invalidateTask.selector;
        sel[4] = handler.directFund.selector;
        sel[5] = handler.togglePause.selector;
        sel[6] = handler.setCap.selector;
        sel[7] = handler.setBatchSize.selector;
        sel[8] = handler.linkPubkey.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sel}));
    }

    function invariant_fundingConservesPooledEth() public view {
        assertFalse(handler.pooledChangedByFunding(), "funding changed pooled ETH");
        assertFalse(handler.inOutNotConserved(), "totalValueInLp fell or totalValueOutOfLp rose by other than the deposits");
        assertFalse(handler.lpBalanceMismatch(), "LP ETH balance fell by other than the deposits");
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

    function invariant_onlyEtherFiAdminFunds() public view {
        assertEq(handler.directFunded(), 0, "a direct LiquidityPool.fundValidators call succeeded");
    }

    function invariant_noUnexpectedOutcome() public view {
        assertFalse(handler.unexpectedFailure(), "a call that should succeed failed, or one that should fail succeeded");
    }

    function afterInvariant() external view {
        console2.log("reports accepted", handler.reportsAccepted());
        console2.log("reports rejected", handler.reportsRejected());
        console2.log("tasks executed", handler.tasksExecuted());
        console2.log("tampered rejected", handler.tamperedRejected());
        console2.log("direct fundings (must be 0)", handler.directFunded());
    }

    /// The handler can build an accepted report and execute its task honestly. If report or task
    /// construction breaks, this fails instead of the invariants passing with nothing exercised.
    function test_handlerReachesHonestExecution() public {
        for (uint256 i = 0; i < 3; i++) handler.linkPubkey(i, i % 2 == 0);
        for (uint256 seed = 1; seed < 40 && handler.taskCount() == 0; seed++) {
            handler.publishReport(seed, 3);
        }
        assertGt(handler.reportsAccepted(), 0, "no report accepted");
        for (uint256 i = 0; i < handler.taskCount() && handler.tasksExecuted() == 0; i++) {
            handler.executeTask(i, 1);
        }
        assertGt(handler.tasksExecuted(), 0, "no honest task executed");
        assertFalse(handler.unexpectedFailure());
        handler.directFund(7, 2);
        assertEq(handler.directFunded(), 0);
    }
}
