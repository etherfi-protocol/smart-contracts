// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {LibCall} from "solady/utils/LibCall.sol";

/// @notice EtherFiNode beacon implementation that can submit approved EIP-8483 registrations.
/// @dev The operating Safe approves the hash of every request byte on the node itself. A relayer
///      then reaches `registerPQ` through `EtherFiNodesManager.forwardExternalCall`, targeting the
///      node, so the manager's role check, per-caller permission and pause all apply.
/// @dev An old implementation can accept either call through its empty fallback.
///      Check the node's submission event and the queue record before marking a request sent.
contract EtherFiNodePQ is EtherFiNode {
    struct PQConfig {
        address queue;
        bytes32 queueCodeHash;
        address verifier;
        bytes32 verifierCodeHash;
    }

    struct PQApproval {
        bytes32 payloadHash;
        uint64 deadline;
        bool submitted;
    }

    /// @dev Namespaced so it cannot collide with the slots used by legacy node versions.
    struct PQStorage {
        mapping(bytes32 pubkeyHash => PQApproval) approvals;
    }

    bytes32 private constant PQ_STORAGE_SLOT = keccak256("etherFiNode.pqRegistration.storage");
    uint256 private constant PQ_REQUEST_LENGTH = 2394;
    uint16 private constant MIN_SWEEP_THRESHOLD_ETH = 32;
    uint16 private constant MAX_SWEEP_THRESHOLD_ETH = 8192;

    address public immutable pqQueue;
    bytes32 public immutable pqQueueCodeHash;
    address public immutable pqVerifier;
    bytes32 public immutable pqVerifierCodeHash;

    error InvalidPQConfiguration();
    error InvalidPQApproval();
    error PQApprovalExists();
    error NoPQApproval();
    error PQApprovalExpired();
    error PQAlreadySubmitted();
    error PQPayloadMismatch();
    error InvalidPQRegistration();
    error InvalidPQThreshold();
    error PQValidatorNotLinked();
    error PQNodeHasPod();
    error PQCodeMismatch();
    error UnexpectedPQQueueResponse();

    event PQRegistrationApproved(
        bytes32 indexed pubkeyHash, bytes32 indexed payloadHash, uint64 deadline
    );
    event PQRegistrationRevoked(bytes32 indexed pubkeyHash, bytes32 indexed payloadHash);
    event PQRegistrationSubmitted(bytes32 indexed pubkeyHash, bytes32 indexed payloadHash);

    modifier onlyOperatingMultisig() {
        // Read through the manager so the node always follows the registry the manager uses.
        EtherFiNodesManager(address(etherFiNodesManager))
            .roleRegistry()
            .onlyOperatingMultisig(msg.sender);
        _;
    }

    /// @param pq Reviewed queue and verifier addresses with their runtime code hashes. Live code is
    ///        checked at submission, so this can be deployed before the endpoints exist.
    constructor(
        address _liquidityPool,
        address _etherFiNodesManager,
        address _eigenPodManager,
        address _delegationManager,
        PQConfig memory pq
    ) EtherFiNode(_liquidityPool, _etherFiNodesManager, _eigenPodManager, _delegationManager) {
        if (
            pq.queue == address(0) || pq.verifier == address(0) || pq.queue == pq.verifier
                || pq.queueCodeHash == 0 || pq.verifierCodeHash == 0
        ) revert InvalidPQConfiguration();

        pqQueue = pq.queue;
        pqQueueCodeHash = pq.queueCodeHash;
        pqVerifier = pq.verifier;
        pqVerifierCodeHash = pq.verifierCodeHash;
    }

    /// @dev Match the inherited payable fallback when a withdrawal has no calldata.
    receive() external payable {}

    /// @notice Authorize one exact registration for a validator that withdraws to this node.
    /// @param pubkeyHash The manager's hash of the 48-byte BLS public key.
    /// @param payloadHash Keccak-256 of the raw EIP-8483 request, including the proof. The proof
    ///        does not cover the VRF root or sweep threshold, so this hash is what fixes them.
    /// @param deadline Timestamp from which the approval can no longer be used.
    function approvePQ(bytes32 pubkeyHash, bytes32 payloadHash, uint64 deadline)
        external
        onlyOperatingMultisig
    {
        PQApproval storage approval = _pqStorage().approvals[pubkeyHash];
        if (approval.payloadHash != 0) revert PQApprovalExists();
        if (payloadHash == 0) revert InvalidPQApproval();
        _checkPQDeadline(deadline);
        _checkPQValidator(pubkeyHash);

        approval.payloadHash = payloadHash;
        approval.deadline = deadline;
        // The registry, manager and pod lookups use STATICCALL.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PQRegistrationApproved(pubkeyHash, payloadHash, deadline);
    }

    /// @notice Clear an unused, expired or submitted approval so that another can replace it.
    /// @dev This cannot cancel a request that has already reached the queue.
    function revokePQ(bytes32 pubkeyHash) external onlyOperatingMultisig {
        mapping(bytes32 => PQApproval) storage approvals = _pqStorage().approvals;
        bytes32 payloadHash = approvals[pubkeyHash].payloadHash;
        if (payloadHash == 0) revert NoPQApproval();

        delete approvals[pubkeyHash];
        // The only external interaction is a static role check.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PQRegistrationRevoked(pubkeyHash, payloadHash);
    }

    /// @notice Submit one approved registration to the queue with this node as the caller.
    /// @dev Only callable by the node itself, through the manager's `forwardExternalCall`.
    ///      Queue inclusion does not mean that consensus accepted the registration.
    /// @return payloadHash The submitted hash. An older implementation returns no data.
    function registerPQ(bytes calldata payload) external returns (bytes32 payloadHash) {
        if (msg.sender != address(this)) revert InvalidCaller();
        // A zero XMSS key marks a consolidation in this queue.
        if (payload.length != PQ_REQUEST_LENGTH || bytes32(payload[48:80]) == 0) {
            revert InvalidPQRegistration();
        }
        uint16 threshold = uint16(bytes2(payload[128:130]));
        if (threshold < MIN_SWEEP_THRESHOLD_ETH || threshold > MAX_SWEEP_THRESHOLD_ETH) {
            revert InvalidPQThreshold();
        }

        bytes32 pubkeyHash = _pubkeyHash(payload[:48]);
        payloadHash = keccak256(payload);
        PQApproval storage approval = _pqStorage().approvals[pubkeyHash];
        if (approval.payloadHash == 0) revert NoPQApproval();
        if (approval.submitted) revert PQAlreadySubmitted();
        if (approval.payloadHash != payloadHash) revert PQPayloadMismatch();
        _checkPQDeadline(approval.deadline);
        _checkPQValidator(pubkeyHash);
        _checkPQCode(pqQueue, pqQueueCodeHash);
        _checkPQCode(pqVerifier, pqVerifierCodeHash);

        // Keep the hash so that any replacement requires an explicit revocation by the Safe.
        approval.submitted = true;
        bytes memory result = LibCall.callContract(pqQueue, 0, payload);
        if (result.length != 0) revert UnexpectedPQQueueResponse();
        // Emit only after the pinned queue accepts the payload and returns no data.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PQRegistrationSubmitted(pubkeyHash, payloadHash);
    }

    /// @inheritdoc EtherFiNode
    /// @dev The queue also accepts consolidations, so a raw forward could skip both the approval
    ///      here and the manager's consolidation rate limit and target checks.
    function forwardExternalCall(address to, bytes calldata data)
        public
        override
        returns (bytes memory)
    {
        if (to == pqQueue) revert ForwardedCallNotAllowed();
        return super.forwardExternalCall(to, data);
    }

    /// @notice Returns the approval recorded for a validator, or zero values when there is none.
    function pqApproval(bytes32 pubkeyHash) external view returns (PQApproval memory) {
        return _pqStorage().approvals[pubkeyHash];
    }

    function _checkPQDeadline(uint64 deadline) private view {
        // EIP-8588 disables registration by execution block timestamp on the same chain.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= deadline) revert PQApprovalExpired();
    }

    /// @dev The queue records this node as the source address, which must be the validator's
    ///      withdrawal address. That holds only when the key is linked here and there is no pod.
    function _checkPQValidator(bytes32 pubkeyHash) private view {
        if (address(etherFiNodesManager.etherFiNodeFromPubkeyHash(pubkeyHash)) != address(this)) {
            revert PQValidatorNotLinked();
        }
        if (address(getEigenPod()) != address(0)) revert PQNodeHasPod();
    }

    function _checkPQCode(address target, bytes32 expected) private view {
        if (target.code.length == 0 || target.codehash != expected) revert PQCodeMismatch();
    }

    function _pqStorage() private pure returns (PQStorage storage $) {
        bytes32 slot = PQ_STORAGE_SLOT;
        assembly {
            $.slot := slot
        }
    }
}
