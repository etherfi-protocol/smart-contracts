// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQInteropSetup} from "@tests/EtherFiNodePQInterop.t.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {
    IEtherFiRateLimiter
} from "@etherfi/governance/rate-limiting/interfaces/IEtherFiRateLimiter.sol";
import {IEigenPod, IEigenPodTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";

contract EtherFiNodePQMigrationTest is PQInteropSetup {
    error QueueDisabled();

    bytes4 private constant MOVE = EtherFiNode.requestPQConsolidation.selector;
    bytes32 internal moves;
    bytes32 internal exits;
    bytes32 internal partials;
    bytes internal source;
    address internal executor = makeAddr("executor");

    function setUp() public override {
        super.setUp();
        source = abi.encodePacked(bytes32(uint256(1) << 255), bytes16(uint128(7)));
        vm.prank(staking);
        manager.linkPubkeyToNode(source, address(node), 2);
        _allow(relayer, MOVE, address(node), true);
        roles.grantRole(roles.EXECUTOR_OPERATIONS_ROLE(), executor);
        vm.deal(executor, 1 ether);
        moves = manager.CONSOLIDATION_REQUEST_LIMIT_ID();
        exits = manager.FULL_EXIT_REQUEST_LIMIT_ID();
        partials = manager.EXIT_REQUEST_LIMIT_ID();
        vm.startPrank(timelock);
        limiter.createNewLimiter(moves, 8192e9, 1);
        limiter.createNewLimiter(exits, 8192e9, 1);
        limiter.createNewLimiter(partials, 8192e9, 1);
        limiter.updateConsumers(moves, address(node), true);
        limiter.updateConsumers(exits, address(manager), true);
        limiter.updateConsumers(partials, address(manager), true);
        vm.stopPrank();
    }

    function _move(bytes memory data) private returns (bytes[] memory) {
        return _forward(relayer, address(node), address(node), abi.encodeWithSelector(MOVE, data));
    }

    function test_PQConsolidationUsesTheSourceNodeAndSharedLimit() public {
        _approve(payload);
        _register(payload);
        _dequeue();
        bytes memory data = abi.encodePacked(source, bytes32(0), _pubkey(payload));
        _approve(data);
        bytes[] memory result = _move(data);
        assertEq(result[0], abi.encode(keccak256(data)));
        assertEq(_dequeue(), abi.encodePacked(address(node), data, bytes2(0)));
        assertEq(limiter.consumable(moves), 0);
    }

    /// @dev Links the key the way production does: by registering it.
    function _linkXMSS() internal returns (bytes memory xmss) {
        _approve(payload);
        _register(payload);
        _dequeue();
        xmss = _xmssKey(payload);
        assertEq(_nodeOf(xmss), address(node));
    }

    function test_RegistrationLinksTheXMSSKeyWithoutALegacyID() public {
        bytes memory xmss = _xmssKey(payload);
        bytes32 xmssHash = manager.calculateValidatorPubkeyHash(xmss);
        assertEq(_nodeOf(xmss), address(0));

        _approve(payload);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IEtherFiNodesManager.PubkeyLinked(xmssHash, address(node), uint256(xmssHash), xmss);
        _register(payload);

        assertEq(_nodeOf(xmss), address(node));
        assertEq(manager.etherfiNodeAddress(uint256(xmssHash)), address(node));
        assertEq(_nodeOf(_pubkey(payload)), address(node));
    }

    function test_ReregisteringTheSameKeyKeepsItsLink() public {
        bytes memory xmss = _linkXMSS();
        bytes memory next = payload;
        next[127] ^= 0x01; // a different VRF root under the same XMSS key
        vm.prank(safe);
        node.revokePQ(key);
        _approve(next);
        _register(next);
        assertEq(_nodeOf(xmss), address(node));
        assertGt(_dequeue().length, 0);
    }

    function test_CannotRegisterAnXMSSKeyLinkedToAnotherNode() public {
        EtherFiNode other = _newNode();
        bytes memory xmss = _xmssKey(payload);
        vm.prank(staking);
        manager.linkPubkeyToNode(xmss, address(other), 3);
        _approve(payload);
        vm.expectRevert(IEtherFiNodesManager.AlreadyLinked.selector);
        _register(payload);
        assertFalse(node.pqApproval(key).submitted);
        assertEq(_nodeOf(xmss), address(other));
        assertEq(_dequeue().length, 0);
    }

    function test_RejectedProofLeavesNoLink() public {
        bytes memory invalid = payload;
        invalid[invalid.length - 1] ^= 0x01;
        _approve(invalid);
        vm.expectRevert();
        _register(invalid);
        assertEq(_nodeOf(_xmssKey(invalid)), address(0));
    }

    function test_OnlyNodesCanLinkAnXMSSKey() public {
        IStakingManager stakingManager = IStakingManager(staking);
        address[4] memory callers = [safe, timelock, relayer, address(manager)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IStakingManager.InvalidCaller.selector);
            stakingManager.linkXMSSKey(new bytes(40));
        }
        vm.startPrank(address(node));
        vm.expectRevert(IStakingManager.InvalidPubKeyLength.selector);
        stakingManager.linkXMSSKey(new bytes(39));
        vm.expectRevert(IStakingManager.InvalidPubKeyLength.selector);
        stakingManager.linkXMSSKey(new bytes(48));
        vm.stopPrank();
    }

    function _withdraw(bytes memory pubkey, uint64 amount) private {
        IEigenPodTypes.WithdrawalRequest[] memory requests =
            new IEigenPodTypes.WithdrawalRequest[](1);
        requests[0] = IEigenPodTypes.WithdrawalRequest(pubkey, amount);
        vm.prank(executor);
        manager.requestExecutionLayerTriggeredWithdrawal{value: 1}(requests);
    }

    function test_XMSSFullExitUses8192ETH() public {
        bytes memory xmss = _linkXMSS();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        vm.expectCall(endpoint, 1, abi.encodePacked(xmss, uint64(0)));
        _withdraw(xmss, 0);
        assertEq(limiter.consumable(exits), 0);
    }

    function test_XMSSPartialWithdrawalChargesOnlyRequestedAmount() public {
        bytes memory xmss = _linkXMSS();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        vm.expectCall(endpoint, 1, abi.encodePacked(xmss, uint64(500e9)));
        _withdraw(xmss, 500e9);
        assertEq(limiter.consumable(partials), 7692e9);
        assertEq(limiter.consumable(exits), 8192e9);
    }

    function test_BLSFullExitUses8192ETH() public {
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        vm.expectCall(endpoint, 1, abi.encodePacked(source, uint64(0)));
        _withdraw(source, 0);
        assertEq(limiter.consumable(exits), 0);
    }

    function test_FullExitFailsBelow8192ETHOfCapacity() public {
        bytes memory xmss = _linkXMSS();
        vm.prank(timelock);
        limiter.setRemaining(exits, 8191e9);
        vm.expectRevert(IEtherFiRateLimiter.LimitExceeded.selector);
        _withdraw(xmss, 0);
    }

    function test_XMSSWithdrawalForwardsExactKeyAndFeeToPod() public {
        bytes memory xmss = _linkXMSS();
        address pod = makeAddr("pod");
        _setPod(address(node), pod);
        vm.mockCall(pod, abi.encodeCall(IEigenPod.restakingDisabled, ()), abi.encode(false));
        vm.mockCall(
            pod, abi.encodeCall(IEigenPod.getWithdrawalRequestFee, ()), abi.encode(uint256(1))
        );
        IEigenPodTypes.WithdrawalRequest[] memory reqs = new IEigenPodTypes.WithdrawalRequest[](1);
        reqs[0] = IEigenPodTypes.WithdrawalRequest(xmss, 32e9);
        bytes memory callData = abi.encodeCall(IEigenPod.requestWithdrawal, (reqs));
        vm.mockCall(pod, callData, bytes(""));
        vm.expectCall(pod, 1, callData);
        _withdraw(xmss, 32e9);
        assertEq(limiter.consumable(partials), 8160e9);
        assertEq(limiter.consumable(exits), 8192e9);
    }

    function test_ConsolidationRequiresExactApprovalAndCannotReplay() public {
        bytes memory data = abi.encodePacked(source, bytes32(0), _pubkey(payload));
        vm.expectRevert(IEtherFiNode.NoPQApproval.selector);
        _move(data);
        _approve(data);
        vm.expectRevert(IEtherFiNode.InvalidCaller.selector);
        node.requestPQConsolidation(data);
        bytes memory other = abi.encodePacked(bytes32(uint256(1) << 255), bytes16(uint128(42)));
        vm.prank(staking);
        manager.linkPubkeyToNode(other, address(node), 3);
        vm.expectRevert(IEtherFiNode.PQPayloadMismatch.selector);
        _move(abi.encodePacked(source, bytes32(0), other));
        _move(data);
        vm.expectRevert(IEtherFiNode.PQAlreadySubmitted.selector);
        _move(data);
    }

    function test_RejectsInvalidConsolidationFieldsAndTargets() public {
        bytes memory target = _pubkey(payload);
        _badMove(abi.encodePacked(source, bytes32(0), source));
        _badMove(abi.encodePacked(source, bytes32(uint256(1)), target));
        _badMove(abi.encodePacked(source, bytes32(0), new bytes(47)));
        _badMove(abi.encodePacked(source, bytes32(0), new bytes(48)));
        _badMove(abi.encodePacked(new bytes(48), bytes32(0), target));
        target[47] ^= 0x01;
        _badMove(abi.encodePacked(source, bytes32(0), target));
        assertEq(limiter.consumable(moves), 8192e9);
    }

    function _badMove(bytes memory data) private {
        vm.expectRevert(IEtherFiNode.InvalidPQConsolidation.selector);
        _move(data);
    }

    function test_ConsolidatesAcrossNodesButRejectsPodTargets() public {
        EtherFiNode other = _newNode();
        bytes memory target = abi.encodePacked(bytes32(uint256(1) << 255), bytes16(uint128(42)));
        vm.prank(staking);
        manager.linkPubkeyToNode(target, address(other), 3);
        bytes memory data = abi.encodePacked(source, bytes32(0), target);
        _approve(data);
        address pod = makeAddr("other pod");
        _setPod(address(other), pod);
        vm.mockCall(pod, abi.encodeCall(IEigenPod.restakingDisabled, ()), abi.encode(false));
        _badMove(data);
        _setPod(address(other), address(0));
        _move(data);
        assertEq(_dequeue(), abi.encodePacked(address(node), data, bytes2(0)));
    }

    function test_ConsolidationRollsBackLimitAndApprovalOnRevert() public {
        bytes memory data = abi.encodePacked(source, bytes32(0), _pubkey(payload));
        _approve(data);
        vm.prank(timelock);
        limiter.updateConsumers(moves, address(node), false);
        vm.expectRevert(IEtherFiRateLimiter.InvalidConsumer.selector);
        _move(data);
        vm.prank(timelock);
        limiter.updateConsumers(moves, address(node), true);
        vm.mockCallRevert(QUEUE, data, abi.encodeWithSelector(QueueDisabled.selector));
        vm.expectRevert(QueueDisabled.selector);
        _move(data);
        assertEq(limiter.consumable(moves), 8192e9);
        assertFalse(node.pqApproval(manager.calculateValidatorPubkeyHash(source)).submitted);
    }

    function test_UnlinkedXMSSDoesNotConsumeExitCapacity() public {
        bytes memory unlinked = abi.encodePacked(bytes8(0), bytes32(uint256(12)), bytes8(uint64(9)));
        vm.expectRevert();
        _withdraw(unlinked, 0);
        assertEq(limiter.consumable(exits), 8192e9);
    }

    function test_ExhaustedFullExitLimitLeavesPartialWithdrawalsOpen() public {
        bytes memory xmss = _linkXMSS();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        _withdraw(source, 0);
        vm.expectRevert(IEtherFiRateLimiter.LimitExceeded.selector);
        _withdraw(xmss, 0);
        _withdraw(xmss, 8192e9);
        assertEq(limiter.consumable(partials), 0);
    }

    function test_MixedBatchChargesEachLimitOnce() public {
        bytes memory xmss = _linkXMSS();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        IEigenPodTypes.WithdrawalRequest[] memory reqs = new IEigenPodTypes.WithdrawalRequest[](2);
        reqs[0] = IEigenPodTypes.WithdrawalRequest(xmss, 100e9);
        reqs[1] = IEigenPodTypes.WithdrawalRequest(source, 0);
        vm.prank(executor);
        manager.requestExecutionLayerTriggeredWithdrawal{value: 2}(reqs);
        assertEq(limiter.consumable(partials), 8092e9);
        assertEq(limiter.consumable(exits), 0);
    }

    function test_MixedWithdrawalBatchReserves8192ETHPerKey() public {
        bytes memory xmss = _linkXMSS();
        vm.startPrank(timelock);
        limiter.setCapacity(exits, 16384e9);
        limiter.setRemaining(exits, 16384e9);
        vm.stopPrank();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        vm.mockCall(endpoint, bytes(""), abi.encode(uint256(1)));
        IEigenPodTypes.WithdrawalRequest[] memory reqs = new IEigenPodTypes.WithdrawalRequest[](2);
        reqs[0] = IEigenPodTypes.WithdrawalRequest(xmss, 0);
        reqs[1] = IEigenPodTypes.WithdrawalRequest(source, 0);
        vm.prank(executor);
        manager.requestExecutionLayerTriggeredWithdrawal{value: 2}(reqs);
        assertEq(limiter.consumable(exits), 0);
    }

    function test_OneApprovalCannotSubmitBothTypes() public {
        bytes memory data = abi.encodePacked(_pubkey(payload), bytes32(0), source);
        _approve(data);
        _move(data);
        vm.expectRevert(IEtherFiNode.PQAlreadySubmitted.selector);
        _register(payload);
        vm.prank(safe);
        node.revokePQ(key);
        _approve(payload);
        _register(payload);
    }

    function test_RegisteredValidatorCannotBecomeAPQSource() public {
        _approve(payload);
        _register(payload);
        bytes memory intoTarget = abi.encodePacked(source, bytes32(0), _pubkey(payload));
        _approve(intoTarget);
        _move(intoTarget);
        _dequeue();
        vm.prank(timelock);
        limiter.setRemaining(moves, 8192e9);

        bytes memory data = abi.encodePacked(_pubkey(payload), bytes32(0), source);
        vm.prank(safe);
        node.revokePQ(key);
        _approve(data);
        vm.expectRevert(IEtherFiNode.PQSourceRegistered.selector);
        _move(data);
        assertEq(limiter.consumable(moves), 8192e9);
        assertEq(_dequeue().length, 0);

        // Replacing its own key is still possible.
        vm.prank(safe);
        node.revokePQ(key);
        _approve(payload);
        _register(payload);
        assertGt(_dequeue().length, 0);
    }

    function test_RejectedRegistrationDoesNotBlockAMove() public {
        bytes memory invalid = payload;
        invalid[invalid.length - 1] ^= 0x01;
        _approve(invalid);
        vm.expectRevert();
        _register(invalid);

        vm.prank(safe);
        node.revokePQ(key);
        bytes memory data = abi.encodePacked(_pubkey(payload), bytes32(0), source);
        _approve(data);
        _move(data);
        assertEq(_dequeue(), abi.encodePacked(address(node), data, bytes2(0)));
    }

    function test_RegisteredValidatorCannotUseTheOrdinaryRouteAsASource() public {
        vm.startPrank(timelock);
        limiter.updateConsumers(moves, address(manager), true);
        limiter.setCapacity(moves, 16384e9);
        limiter.setRemaining(moves, 16384e9);
        vm.stopPrank();
        vm.mockCall(
            node.CONSOLIDATION_REQUEST_PREDEPLOY(), bytes(""), abi.encode(uint256(1))
        );
        bytes memory registered = _pubkey(payload);
        _consolidate(registered, source);

        _approve(payload);
        _register(payload);
        vm.expectRevert(IEtherFiNode.PQSourceRegistered.selector);
        _consolidate(registered, source);
        // It can still receive stake and switch to compounding.
        _consolidate(source, registered);
        _consolidate(registered, registered);
    }

    function test_ConsolidationReserves8192ETHForEitherKeyType() public {
        vm.startPrank(timelock);
        limiter.updateConsumers(moves, address(manager), true);
        limiter.setCapacity(moves, 32768e9);
        limiter.setRemaining(moves, 32768e9);
        vm.stopPrank();
        vm.mockCall(
            node.CONSOLIDATION_REQUEST_PREDEPLOY(), bytes(""), abi.encode(uint256(1))
        );
        bytes memory xmss = _linkXMSS();

        _consolidate(xmss, source);
        assertEq(limiter.consumable(moves), 24576e9);
        _consolidate(source, xmss);
        assertEq(limiter.consumable(moves), 16384e9);
        _consolidate(xmss, xmss);
        assertEq(limiter.consumable(moves), 16384e9);

        IEigenPodTypes.ConsolidationRequest[] memory mixed =
            new IEigenPodTypes.ConsolidationRequest[](2);
        mixed[0] = IEigenPodTypes.ConsolidationRequest(xmss, source);
        mixed[1] = IEigenPodTypes.ConsolidationRequest(source, xmss);
        vm.prank(executor);
        manager.requestConsolidation{value: 2}(mixed);
        assertEq(limiter.consumable(moves), 0);
    }

    function test_XMSSConsolidationFailsWithOnlyLegacyCapacity() public {
        bytes memory xmss = _linkXMSS();
        vm.startPrank(timelock);
        limiter.updateConsumers(moves, address(manager), true);
        limiter.setRemaining(moves, 8191e9);
        vm.stopPrank();
        vm.expectRevert(IEtherFiRateLimiter.LimitExceeded.selector);
        _consolidate(xmss, source);
    }

    function _consolidate(bytes memory from, bytes memory to) private {
        IEigenPodTypes.ConsolidationRequest[] memory requests =
            new IEigenPodTypes.ConsolidationRequest[](1);
        requests[0] = IEigenPodTypes.ConsolidationRequest(from, to);
        vm.prank(executor);
        manager.requestConsolidation{value: 1}(requests);
    }

    function test_RuntimeFitsEIP170() public view {
        assertLe(address(manager).code.length, 24576);
        assertLe(beacon.implementation().code.length, 24576);
    }
}
