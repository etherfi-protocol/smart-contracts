// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQNodeSetup} from "@tests/common/PQNodeSetup.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {LibCall} from "solady/utils/LibCall.sol";
import {Pausable} from "@etherfi/governance/utils/Pausable.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";

contract PQTestQueue {
    address public caller;
    error QueueDisabled();

    fallback() external {
        caller = msg.sender;
    }
}

contract EtherFiNodePQTest is PQNodeSetup {
    address internal queue;
    bytes internal payload;
    bytes32 internal key;

    function setUp() public {
        _setUpCurrentNode();
        queue = address(new PQTestQueue());
        _setQueue(queue);
        vm.mockCall(queue, bytes(""), bytes(""));
        payload = abi.encodePacked(
            bytes32(uint256(1) << 255),
            bytes16(uint128(2)),
            bytes32(uint256(3)),
            bytes8(uint64(4)),
            bytes32(uint256(5)),
            bytes8(uint64(6)),
            uint16(8192),
            new bytes(2264)
        );
        key = _link(payload);
        _allowRelay(relayer, true);
    }

    function test_relayerSubmitsTheExactApprovedBytesOnce() public {
        bytes memory data = payload;
        bytes32 payloadHash = keccak256(data);
        _approve(data);

        vm.expectEmit(true, true, true, true, address(node));
        emit IEtherFiNode.PQRegistrationSubmitted(key, payloadHash);
        vm.expectCall(queue, 0, data);
        bytes[] memory result = _register(data);

        assertEq(result.length, 1);
        assertEq(result[0], abi.encode(payloadHash));
        assertTrue(node.pqApproval(key).submitted);
        _reject(data, IEtherFiNode.PQAlreadySubmitted.selector);
    }

    function test_approvalSurvivesAnotherUpgrade() public {
        _approve(payload);
        beacon.upgradeTo(address(_currentImplementation()));
        _register(payload);
        assertTrue(node.pqApproval(key).submitted);
    }

    function test_onlyTheNodeItselfMayCallRegister() public {
        _approve(payload);
        address[3] memory callers = [relayer, safe, address(manager)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IEtherFiNode.InvalidCaller.selector);
            node.registerPQ(payload);
        }
    }

    function test_anotherNodeCannotRelayToThisNode() public {
        _approve(payload);
        address other = address(_newNode());
        bytes memory data = abi.encodeCall(EtherFiNode.registerPQ, (payload));
        vm.expectRevert(IEtherFiNode.InvalidCaller.selector);
        _forward(relayer, other, address(node), data);
    }

    function test_relayNeedsBothTheRoleAndTheNodePermission() public {
        _approve(payload);
        address other = makeAddr("other housekeeping key");
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), other);
        bytes memory data = abi.encodeCall(EtherFiNode.registerPQ, (payload));
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(other, address(node), address(node), data);

        roles.revokeRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), relayer);
        _reject(payload, RoleRegistry.OnlyEigenpodOperations.selector);
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), relayer);
        _allowRelay(relayer, false);
        _reject(payload, IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
    }

    function test_genericForwardCannotReachTheQueueEvenWhenWhitelisted() public {
        bytes4 prefix = bytes4(bytes(payload));
        PQTestQueue other = new PQTestQueue();
        _allow(relayer, prefix, address(other), true);
        _forward(relayer, address(node), address(other), payload);
        assertEq(other.caller(), address(node));

        // The manager permits this call, so the rejection comes from the node.
        _allow(relayer, prefix, queue, true);
        assertTrue(manager.allowedForwardedExternalCalls(relayer, prefix, queue));
        bytes memory data = payload;
        vm.expectRevert(IEtherFiNode.ForwardedCallNotAllowed.selector);
        _forward(relayer, address(node), queue, data);
        assertFalse(node.pqApproval(key).submitted);
    }

    function test_forwardStillRequiresTheManager() public {
        vm.prank(relayer);
        vm.expectRevert(IEtherFiNode.InvalidCaller.selector);
        node.forwardExternalCall(makeAddr("target"), payload);
    }

    function test_onlySafeMayApproveAndRevoke() public {
        bytes32 payloadHash = keccak256(payload);
        vm.prank(relayer);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        node.approvePQ(key, payloadHash, 1 days);

        _approve(payload);
        vm.prank(relayer);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        node.revokePQ(key);
    }

    function test_nodeCannotApproveThroughAForwardedSelfCall() public {
        _allow(relayer, EtherFiNode.approvePQ.selector, address(node), true);
        bytes memory data = abi.encodeCall(EtherFiNode.approvePQ, (key, keccak256(payload), 1 days));
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        _forward(relayer, address(node), address(node), data);
    }

    function test_rejectsInvalidApprovals() public {
        bytes32 payloadHash = keccak256(payload);
        uint64 deadline = uint64(block.timestamp + 1 days);
        vm.startPrank(safe);
        vm.expectRevert(IEtherFiNode.InvalidPQApproval.selector);
        node.approvePQ(key, bytes32(0), deadline);
        vm.expectRevert(IEtherFiNode.PQApprovalExpired.selector);
        node.approvePQ(key, payloadHash, uint64(block.timestamp));
        vm.expectRevert(IEtherFiNode.PQValidatorNotLinked.selector);
        node.approvePQ(bytes32(uint256(1)), payloadHash, deadline);
        vm.expectRevert(IEtherFiNode.NoPQApproval.selector);
        node.revokePQ(key);
        vm.stopPrank();
    }

    function test_rejectsApprovalOnANodeTheKeyIsNotLinkedTo() public {
        EtherFiNode other = _newNode();
        bytes32 payloadHash = keccak256(payload);
        vm.prank(safe);
        vm.expectRevert(IEtherFiNode.PQValidatorNotLinked.selector);
        other.approvePQ(key, payloadHash, 1 days);
    }

    function test_rejectsNodesWithAPodAtApprovalAndSubmission() public {
        bytes32 payloadHash = keccak256(payload);
        _setPod(address(node), makeAddr("pod"));
        vm.prank(safe);
        vm.expectRevert(IEtherFiNode.PQNodeHasPod.selector);
        node.approvePQ(key, payloadHash, 1 days);

        _setPod(address(node), address(0));
        _approve(payload);
        _setPod(address(node), makeAddr("pod"));
        _reject(payload, IEtherFiNode.PQNodeHasPod.selector);
    }

    function test_rejectsPayloadSubstitution() public {
        _approve(payload);
        uint256[3] memory offsets = [uint256(90), 129, 2393]; // VRF root, threshold, proof
        for (uint256 i; i < offsets.length; ++i) {
            bytes memory changed = payload;
            changed[offsets[i]] ^= 0x01;
            // 8192 is the maximum, so lower the high byte to stay inside the threshold range.
            if (offsets[i] == 129) changed[128] = 0x08;
            _reject(changed, IEtherFiNode.PQPayloadMismatch.selector);
        }
        assertFalse(node.pqApproval(key).submitted);
    }

    function test_rejectsAnUnapprovedKey() public {
        _approve(payload);
        bytes memory changed = payload;
        changed[47] ^= 0x01;
        _reject(changed, IEtherFiNode.NoPQApproval.selector);
    }

    function test_rejectsIncorrectLengthsAndConsolidations() public {
        uint256[4] memory lengths = [uint256(0), 128, 2393, 2395];
        for (uint256 i; i < lengths.length; ++i) {
            _reject(new bytes(lengths[i]), IEtherFiNode.InvalidPQRegistration.selector);
        }

        bytes memory marker = payload;
        marker[79] = 0x00;
        _approve(marker);
        _reject(marker, IEtherFiNode.InvalidPQRegistration.selector);
    }

    function test_acceptsTheMinimumThreshold() public {
        bytes memory changed = _withThreshold(32);
        _approve(changed);
        _register(changed);
        assertTrue(node.pqApproval(key).submitted);
    }

    function testFuzz_rejectsInvalidThreshold(uint16 threshold) public {
        vm.assume(threshold < 32 || threshold > 8192);
        bytes memory changed = _withThreshold(threshold);
        _approve(changed);
        _reject(changed, IEtherFiNode.InvalidPQThreshold.selector);
    }

    function test_rejectsExpiredApprovals() public {
        _approve(payload);
        vm.warp(block.timestamp + 1 days);
        _reject(payload, IEtherFiNode.PQApprovalExpired.selector);
    }

    function test_replacementRequiresRevocationBeforeAndAfterSubmission() public {
        bytes memory next = payload;
        next[88] ^= 0x01;
        _approve(payload);
        _rejectApproval(next);
        _register(payload);
        _rejectApproval(next);

        vm.prank(safe);
        node.revokePQ(key);
        _reject(payload, IEtherFiNode.NoPQApproval.selector);
        _approve(next);
        _reject(payload, IEtherFiNode.PQPayloadMismatch.selector);
        _register(next);
        assertTrue(node.pqApproval(key).submitted);
    }

    function test_managerPauseStopsSubmissionButNotRevocation() public {
        _approve(payload);
        vm.prank(safe);
        manager.pause();
        _reject(payload, Pausable.ContractPaused.selector);

        vm.startPrank(safe);
        node.revokePQ(key);
        manager.unpause();
        vm.stopPrank();
        _reject(payload, IEtherFiNode.NoPQApproval.selector);
    }

    function test_onlyTheOperatingTimelockSetsTheQueue() public {
        _setUpCurrentNode();
        StakingManager staker = StakingManager(payable(staking));
        address[2] memory callers = [safe, relayer];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
            staker.setPQQueue(queue);
        }
        vm.expectEmit(staking);
        emit IStakingManager.PQQueueSet(queue);
        _setQueue(queue);
        assertEq(staker.pqQueue(), queue);
    }

    function test_theQueueMustHaveCodeAndCanBeSetOnlyOnce() public {
        address replacement = address(new PQTestQueue());
        vm.expectRevert(IStakingManager.InvalidPQQueue.selector);
        _setQueue(replacement);

        _setUpCurrentNode();
        address[2] memory empty = [address(0), makeAddr("no code")];
        for (uint256 i; i < empty.length; ++i) {
            vm.expectRevert(IStakingManager.InvalidPQQueue.selector);
            _setQueue(empty[i]);
        }
        assertEq(StakingManager(payable(staking)).pqQueue(), address(0));
    }

    function test_submissionWaitsUntilTheQueueIsSet() public {
        _setUpCurrentNode();
        _link(payload);
        _allowRelay(relayer, true);
        _approve(payload);
        _reject(payload, LibCall.TargetIsNotContract.selector);
        assertFalse(node.pqApproval(key).submitted);

        _setQueue(queue);
        _register(payload);
        assertTrue(node.pqApproval(key).submitted);
    }

    function test_revertingQueueDoesNotConsumeTheApproval() public {
        _approve(payload);
        vm.mockCallRevert(
            queue, payload, abi.encodeWithSelector(PQTestQueue.QueueDisabled.selector)
        );
        _reject(payload, PQTestQueue.QueueDisabled.selector);
        assertFalse(node.pqApproval(key).submitted);
        vm.mockCall(queue, payload, bytes(""));
        _register(payload);
        assertTrue(node.pqApproval(key).submitted);
    }

    function test_rejectsUnexpectedQueueResponse() public {
        _approve(payload);
        vm.mockCall(queue, payload, hex"01");
        _reject(payload, IEtherFiNode.UnexpectedPQQueueResponse.selector);
    }

    function _withThreshold(uint16 threshold) internal view returns (bytes memory changed) {
        changed = payload;
        changed[128] = bytes2(threshold)[0];
        changed[129] = bytes2(threshold)[1];
    }

    function _reject(bytes memory data, bytes4 reason) internal {
        vm.expectRevert(reason);
        _register(data);
    }

    function _rejectApproval(bytes memory data) internal {
        vm.prank(safe);
        vm.expectRevert(IEtherFiNode.PQApprovalExists.selector);
        node.approvePQ(key, keccak256(data), uint64(block.timestamp + 1 days));
    }
}
