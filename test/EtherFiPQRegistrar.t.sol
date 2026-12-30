// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQRegistrarSetup} from "@tests/common/PQRegistrarSetup.sol";
import {EtherFiPQRegistrar} from "@etherfi/staking/EtherFiPQRegistrar.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {Pausable} from "@etherfi/governance/utils/Pausable.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";

contract TestRegistrationQueue {
    address public caller;
    bytes public request;
    bool public disabled;

    error QueueDisabled();

    function setDisabled(bool value) external {
        disabled = value;
    }

    fallback() external {
        if (disabled) revert QueueDisabled();
        caller = msg.sender;
        request = msg.data;
    }
}

contract EtherFiPQRegistrarTest is PQRegistrarSetup {
    TestRegistrationQueue internal queue;
    address internal verifier = makeAddr("verifier");
    bytes internal payload;
    bytes32 internal key;

    function setUp() public {
        queue = new TestRegistrationQueue();
        vm.etch(verifier, hex"60006000f3");
        _setUpRegistrar(address(queue), verifier);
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
        key = _linkAndAllow(payload);
    }

    function test_onlyTheApprovedNodeForwardsTheExactBytesOnce() public {
        _approve(payload);
        vm.prank(operator);
        registrar.register(payload);
        assertEq(queue.caller(), address(node));
        assertEq(queue.request(), payload);
        _reject(payload, EtherFiPQRegistrar.UnauthorizedOperator.selector);
    }

    function test_deployBeforeQueueAndVerifierExist() public {
        bytes memory queueCode = address(queue).code;
        bytes memory verifierCode = verifier.code;
        address target = makeAddr("future queue");
        address proofVerifier = makeAddr("future verifier");
        registrar = new EtherFiPQRegistrar(
            manager, target, keccak256(queueCode), proofVerifier, keccak256(verifierCode)
        );
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), address(registrar));
        _allowPrefix(bytes4(bytes(payload)), true);
        _approve(payload);
        _reject(payload, EtherFiPQRegistrar.CodeMismatch.selector);
        vm.etch(target, queueCode);
        _reject(payload, EtherFiPQRegistrar.CodeMismatch.selector);
        vm.etch(proofVerifier, verifierCode);
        vm.prank(operator);
        registrar.register(payload);
        assertEq(TestRegistrationQueue(target).caller(), address(node));
    }

    function test_rejectsInvalidDeploymentInputs() public {
        vm.expectRevert(EtherFiPQRegistrar.InvalidConfiguration.selector);
        new EtherFiPQRegistrar(manager, address(queue), 0, verifier, verifier.codehash);
        vm.expectRevert(EtherFiPQRegistrar.InvalidConfiguration.selector);
        new EtherFiPQRegistrar(manager, verifier, verifier.codehash, verifier, verifier.codehash);
    }

    function test_minimumThreshold() public {
        bytes memory changed = payload;
        changed[128] = 0x00;
        changed[129] = 0x20;
        _approve(changed);
        vm.prank(operator);
        registrar.register(changed);
        assertEq(queue.request(), changed);
    }

    function test_approvalRemainsValidAfterManagerPauseAndUnpause() public {
        _approve(payload);
        vm.prank(safe);
        manager.pause();
        _reject(payload, Pausable.ContractPaused.selector);
        vm.prank(safe);
        manager.unpause();
        vm.prank(operator);
        registrar.register(payload);
        assertEq(queue.caller(), address(node));
    }

    function test_rejectsOperatorAndPayloadSubstitution() public {
        _approve(payload);
        vm.expectRevert(EtherFiPQRegistrar.UnauthorizedOperator.selector);
        registrar.register(payload);
        bytes memory changed = payload;
        changed[90] ^= 0x01;
        _reject(changed, EtherFiPQRegistrar.PayloadMismatch.selector);
        changed = payload;
        changed[128] = 0x08;
        _reject(changed, EtherFiPQRegistrar.PayloadMismatch.selector);
        changed = payload;
        changed[2393] ^= 0x01;
        _reject(changed, EtherFiPQRegistrar.PayloadMismatch.selector);
        assertEq(queue.caller(), address(0));
    }

    function test_rejectsUnapprovedBLSKeyWithSamePrefix() public {
        _approve(payload);
        bytes memory changed = payload;
        changed[47] ^= 0x01;
        _reject(changed, EtherFiPQRegistrar.UnauthorizedOperator.selector);
    }

    function test_rejectsValue() public {
        _approve(payload);
        vm.deal(operator, 1 ether);
        vm.prank(operator);
        (bool ok,) = address(registrar).call{value: 1}(
            abi.encodeCall(EtherFiPQRegistrar.register, (payload))
        );
        assertFalse(ok);
        assertEq(queue.caller(), address(0));
    }

    function test_rejectsConsolidationAndIncorrectLengths() public {
        bytes memory consolidation = abi.encodePacked(_pubkey(payload), new bytes(80));
        _approve(consolidation);
        _reject(consolidation, EtherFiPQRegistrar.InvalidRegistration.selector);
        _reject(new bytes(0), EtherFiPQRegistrar.InvalidRegistration.selector);
        _reject(new bytes(2393), EtherFiPQRegistrar.InvalidRegistration.selector);
        _reject(new bytes(2395), EtherFiPQRegistrar.InvalidRegistration.selector);
    }

    function test_rejectsConsolidationMarkerEvenWithRegistrationLength() public {
        bytes memory changed = payload;
        changed[79] = 0x00;
        _approve(changed);
        _reject(changed, EtherFiPQRegistrar.InvalidRegistration.selector);
    }

    function testFuzz_rejectsInvalidThreshold(uint16 threshold) public {
        vm.assume(threshold < 32 || threshold > 8192);
        bytes memory changed = payload;
        changed[128] = bytes2(threshold)[0];
        changed[129] = bytes2(threshold)[1];
        _approve(changed);
        _reject(changed, EtherFiPQRegistrar.InvalidThreshold.selector);
    }

    function test_onlySafeMayApproveAndRevoke() public {
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        registrar.approve(key, address(node), operator, keccak256(payload), 1 days);
        _approve(payload);
        vm.prank(operator);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        registrar.revoke(key);
    }

    function test_rejectsWrongNodeAndUnlinkedKey() public {
        vm.startPrank(safe);
        vm.expectRevert(EtherFiPQRegistrar.InvalidNode.selector);
        registrar.approve(key, address(this), operator, keccak256(payload), 1 days);
        vm.expectRevert(EtherFiPQRegistrar.InvalidNode.selector);
        registrar.approve(bytes32(0), address(node), operator, keccak256(payload), 1 days);
        vm.stopPrank();
    }

    function test_rechecksWithdrawalCredentialsAtSubmission() public {
        _approve(payload);
        address pod = makeAddr("pod");
        vm.mockCall(pod, abi.encodeWithSignature("restakingDisabled()"), abi.encode(false));
        _setPod(pod);
        _reject(payload, EtherFiPQRegistrar.InvalidNode.selector);
    }

    function test_rejectsPodBackedValidatorsAtApproval() public {
        address pod = makeAddr("pod");
        vm.mockCall(pod, abi.encodeWithSignature("restakingDisabled()"), abi.encode(false));
        _setPod(pod);
        vm.prank(safe);
        vm.expectRevert(EtherFiPQRegistrar.InvalidNode.selector);
        registrar.approve(key, address(node), operator, keccak256(payload), 1 days);
    }

    function test_rejectsInvalidApprovals() public {
        bytes32 hash = keccak256(payload);
        uint64 deadline = uint64(block.timestamp + 1 days);
        vm.startPrank(safe);
        vm.expectRevert(EtherFiPQRegistrar.InvalidApproval.selector);
        registrar.approve(key, address(node), address(0), hash, deadline);
        vm.expectRevert(EtherFiPQRegistrar.InvalidApproval.selector);
        registrar.approve(key, address(node), safe, hash, deadline);
        vm.expectRevert(EtherFiPQRegistrar.InvalidApproval.selector);
        registrar.approve(key, address(node), operator, bytes32(0), deadline);
        vm.expectRevert(EtherFiPQRegistrar.Expired.selector);
        registrar.approve(key, address(node), operator, hash, uint64(block.timestamp));
        vm.stopPrank();
    }

    function test_replacementRequiresExplicitRevocationAndFreshApproval() public {
        _approve(payload);
        bytes memory next = payload;
        next[88] ^= 0x01;
        vm.prank(safe);
        vm.expectRevert(EtherFiPQRegistrar.ApprovalExists.selector);
        registrar.approve(key, address(node), operator, keccak256(next), 1 days);
        vm.prank(operator);
        registrar.register(payload);
        vm.prank(safe);
        vm.expectRevert(EtherFiPQRegistrar.ApprovalExists.selector);
        registrar.approve(key, address(node), operator, keccak256(next), 1 days);
        vm.prank(safe);
        registrar.revoke(key);
        _approve(next);
        _reject(payload, EtherFiPQRegistrar.PayloadMismatch.selector);
        vm.prank(operator);
        registrar.register(next);
        assertEq(queue.request(), next);
    }

    function test_rejectsExpiredApprovals() public {
        _approve(payload);
        vm.warp(block.timestamp + 1 days);
        _reject(payload, EtherFiPQRegistrar.Expired.selector);
    }

    function test_approvalRevocableDuringPause() public {
        _approve(payload);
        vm.prank(safe);
        registrar.pause();
        _reject(payload, Pausable.ContractPaused.selector);
        vm.startPrank(safe);
        registrar.revoke(key);
        registrar.unpause();
        vm.stopPrank();
        _reject(payload, EtherFiPQRegistrar.UnauthorizedOperator.selector);
    }

    function test_rejectsUnreviewedQueueOrVerifierCode() public {
        _approve(payload);
        bytes memory code = verifier.code;
        vm.etch(verifier, "");
        _reject(payload, EtherFiPQRegistrar.CodeMismatch.selector);
        vm.etch(verifier, hex"00");
        _reject(payload, EtherFiPQRegistrar.CodeMismatch.selector);
        vm.etch(verifier, code);
        vm.etch(address(queue), hex"00");
        _reject(payload, EtherFiPQRegistrar.CodeMismatch.selector);
    }

    function test_revertingQueueDoesNotConsumeApproval() public {
        _approve(payload);
        queue.setDisabled(true);
        _reject(payload, TestRegistrationQueue.QueueDisabled.selector);
        queue.setDisabled(false);
        vm.prank(operator);
        registrar.register(payload);
        assertEq(queue.caller(), address(node));
    }

    function test_rejectsUnexpectedQueueResponse() public {
        _approve(payload);
        vm.mockCall(address(queue), payload, hex"01");
        _reject(payload, EtherFiPQRegistrar.UnexpectedQueueResponse.selector);
    }

    function test_managerRoleAndPrefixCanEachStopSubmission() public {
        _approve(payload);
        roles.revokeRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), address(registrar));
        _reject(payload, RoleRegistry.OnlyEigenpodOperations.selector);
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), address(registrar));
        _allowPrefix(bytes4(bytes(payload)), false);
        _reject(payload, IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
    }

    function _reject(bytes memory data, bytes4 reason) internal {
        vm.prank(operator);
        vm.expectRevert(reason);
        registrar.register(data);
    }
}
