// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Pausable} from "@etherfi/governance/utils/Pausable.sol";
import {RolesLibrary} from "@etherfi/governance/utils/RolesLibrary.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";

/// @notice Submit approved EIP-8483 validator registrations from podless EtherFiNodes.
/// @dev The operating Safe approves every byte, including the VRF root and sweep threshold.
///      The queue verifies the proof of possession. Consensus checks the withdrawal address.
contract EtherFiPQRegistrar is Pausable {
    struct Approval {
        address operator;
        uint64 deadline;
        address node;
        bytes32 payloadHash;
    }

    EtherFiNodesManager public immutable manager;
    address public immutable queue;
    bytes32 public immutable queueCodeHash;
    address public immutable verifier;
    bytes32 public immutable verifierCodeHash;

    mapping(bytes32 pubkeyHash => Approval) public approvals;

    error InvalidConfiguration();
    error InvalidNode();
    error InvalidApproval();
    error ApprovalExists();
    error NoApproval();
    error InvalidRegistration();
    error InvalidThreshold();
    error UnauthorizedOperator();
    error Expired();
    error PayloadMismatch();
    error CodeMismatch();
    error UnexpectedQueueResponse();

    event Approved(
        bytes32 indexed pubkeyHash,
        address indexed node,
        address indexed operator,
        bytes32 payloadHash,
        uint64 deadline
    );
    event Revoked(bytes32 indexed pubkeyHash, bytes32 indexed payloadHash);
    event Submitted(bytes32 indexed pubkeyHash, address indexed node, bytes32 indexed payloadHash);

    /// @dev Pin reviewed runtime hashes before deployment. Check live code at submission.
    constructor(
        EtherFiNodesManager nodesManager,
        address validatorQueue,
        bytes32 queueHash,
        address xmssVerifier,
        bytes32 verifierHash
    ) RolesLibrary(address(nodesManager.roleRegistry())) {
        if (
            validatorQueue == address(0) || xmssVerifier == address(0)
                || validatorQueue == xmssVerifier || queueHash == 0 || verifierHash == 0
                || address(roleRegistry).code.length == 0
        ) revert InvalidConfiguration();

        manager = nodesManager;
        queue = validatorQueue;
        queueCodeHash = queueHash;
        verifier = xmssVerifier;
        verifierCodeHash = verifierHash;
    }

    /// @notice Authorize one operator to submit the exact registration before the deadline.
    /// @param pubkeyHash NodesManager's hash of the 48-byte BLS public key.
    /// @param payloadHash Keccak-256 of the raw EIP-8483 request, including the proof.
    function approve(
        bytes32 pubkeyHash,
        address node,
        address operator,
        bytes32 payloadHash,
        uint64 deadline
    ) external onlyOperatingMultisig whenNotPaused {
        if (approvals[pubkeyHash].payloadHash != 0) revert ApprovalExists();
        if (operator == address(0) || operator == msg.sender || payloadHash == 0) {
            revert InvalidApproval();
        }
        _checkDeadline(deadline);
        _checkNode(pubkeyHash, node);
        approvals[pubkeyHash] = Approval(operator, deadline, node, payloadHash);
        // Registry and node lookups use STATICCALL and cannot emit logs or modify approvals.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Approved(pubkeyHash, node, operator, payloadHash, deadline);
    }

    /// @notice Clear an outstanding or spent authorization before approving a replacement.
    /// @dev This cannot cancel a request that has reached the Ethereum queue.
    function revoke(bytes32 pubkeyHash) external onlyOperatingMultisig {
        bytes32 payloadHash = approvals[pubkeyHash].payloadHash;
        if (payloadHash == 0) revert NoApproval();
        delete approvals[pubkeyHash];
        emit Revoked(pubkeyHash, payloadHash);
    }

    /// @notice Forward one registration. A successful submission still needs consensus finality.
    function register(bytes calldata payload) external whenNotPaused {
        if (payload.length != 2394 || bytes32(payload[48:80]) == 0) revert InvalidRegistration();
        uint16 threshold = uint16(bytes2(payload[128:130]));
        if (threshold < 32 || threshold > 8192) revert InvalidThreshold();

        bytes32 pubkeyHash = manager.calculateValidatorPubkeyHash(payload[:48]);
        Approval memory approval = approvals[pubkeyHash];
        if (msg.sender != approval.operator) revert UnauthorizedOperator();
        _checkDeadline(approval.deadline);
        if (keccak256(payload) != approval.payloadHash) revert PayloadMismatch();
        _checkNode(pubkeyHash, approval.node);
        _checkCode(queue, queueCodeHash);
        _checkCode(verifier, verifierCodeHash);

        // Retain the hash so replacing a submission requires an explicit Safe revocation.
        delete approvals[pubkeyHash].operator;
        // All prior external calls are static. Forwarding failure reverts this event.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Submitted(pubkeyHash, approval.node, approval.payloadHash);
        address[] memory nodes = new address[](1);
        nodes[0] = approval.node;
        bytes[] memory requests = new bytes[](1);
        requests[0] = payload;
        bytes[] memory result = manager.forwardExternalCall(nodes, requests, queue);
        if (result.length != 1 || result[0].length != 0) revert UnexpectedQueueResponse();
    }

    function _checkDeadline(uint64 deadline) internal view {
        // EIP-8588 disables registration by execution block timestamp on the same chain.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= deadline) revert Expired();
    }

    function _checkNode(bytes32 pubkeyHash, address node) internal view {
        if (
            node == address(0) || address(manager.etherFiNodeFromPubkeyHash(pubkeyHash)) != node
                || manager.withdrawalCredentialTarget(node) != node
        ) revert InvalidNode();
    }

    function _checkCode(address target, bytes32 expected) internal view {
        if (target.code.length == 0 || target.codehash != expected) revert CodeMismatch();
    }
}
