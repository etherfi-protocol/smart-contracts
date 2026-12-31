// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {ILiquidityPool} from "@etherfi/core/interfaces/ILiquidityPool.sol";

import {IDelegationManager} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {IDelegationManagerTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {IEigenPodManager} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";
import {IEigenPod} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";
import {IStrategy} from "@etherfi/interfaces/eigenlayer-interfaces/IStrategy.sol";
import {BeaconChainProofs} from "@eigenlayer-libraries/BeaconChainProofs.sol";

import {IERC20} from "@openzeppelin/contracts/interfaces/IERC20.sol";
import {LibCall} from "solady/utils/LibCall.sol";

contract EtherFiNode is IEtherFiNode {
    //---------------------------------------------------------------------------
    //-----------------------------  Storage  -----------------------------------
    //---------------------------------------------------------------------------
    LegacyNodeState legacyState; // all legacy state in this contract has been deprecated

    struct PQApproval {
        bytes32 payloadHash;
        uint64 deadline;
        bool submitted;
    }

    /// @dev Namespaced so it cannot collide with the slots used by legacy node versions.
    struct PQStorage {
        mapping(bytes32 pubkeyHash => PQApproval) approvals;
        /// @dev Set when a registration is submitted and never cleared, including by `revokePQ`.
        mapping(bytes32 pubkeyHash => bool) registered;
    }

    bytes32 private constant PQ_STORAGE_SLOT = keccak256("etherFiNode.pqRegistration.storage");
    uint256 private constant PQ_REQUEST_LENGTH = 2394;
    uint16 private constant MIN_SWEEP_THRESHOLD_ETH = 32;
    uint16 private constant MAX_SWEEP_THRESHOLD_ETH = 8192;

    // Ethereum execution-specs ad16ad09. Verify both deployments before the beacon upgrade.
    address public constant pqQueue = 0x8b60B223EedAaffD3d87794C0233a8cB540a8483;
    address public constant pqVerifier = 0xF6CC809047689a1aDf3cee4F53D6F1aA980c8483;
    bytes32 public constant pqQueueCodeHash =
        0x41b415a30bf54531b9d83eff972e923f1f0ac593f7ea68250da2c995b6941726;
    bytes32 public constant pqVerifierCodeHash =
        0xd3ac6a26159bcd73f8cca31bc226f7d03d16c3ade23630c7f7f2073e1a85a560;

    error InvalidPQConsolidation();
    error PQSourceRegistered();
    error InvalidPQApproval();
    error PQApprovalExists();
    error NoPQApproval();
    error PQApprovalExpired();
    error PQAlreadySubmitted();
    error PQPayloadMismatch();
    error InvalidPQRegistration();
    error InvalidPQThreshold();
    error EmptyPQVRFRoot();
    error PQValidatorNotLinked();
    error PQNodeHasPod();
    error PQCodeMismatch();
    error UnexpectedPQQueueResponse();

    event PQConsolidationSubmitted(
        bytes32 indexed sourceHash, bytes32 indexed targetHash, bytes32 indexed payloadHash
    );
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

    //--------------------------------------------------------------------------------------
    //-----------------------------  IMMUTABLES  --------------------------------------------
    //--------------------------------------------------------------------------------------
    ILiquidityPool public immutable liquidityPool;
    IEtherFiNodesManager public immutable etherFiNodesManager;
    IEigenPodManager public immutable eigenPodManager;
    IDelegationManager public immutable delegationManager;

    //--------------------------------------------------------------------------------------
    //-----------------------------  CONSTANTS  --------------------------------------------
    //--------------------------------------------------------------------------------------
    uint32 public constant EIGENLAYER_WITHDRAWAL_DELAY_BLOCKS = 100800;
    address public constant BEACON_ETH_STRATEGY_ADDRESS = address(0xbeaC0eeEeeeeEEeEeEEEEeeEEeEeeeEeeEEBEaC0);
    /// @dev EIP-7002 withdrawal request predeploy. Called directly for validators whose
    ///      withdrawal credentials point at this node rather than at an EigenPod.
    address public constant WITHDRAWAL_REQUEST_PREDEPLOY = 0x00000961Ef480Eb55e80D19ad83579A64c007002;
    /// @dev EIP-7251 consolidation request predeploy. Called directly for validators whose
    ///      withdrawal credentials point at this node rather than at an EigenPod.
    address public constant CONSOLIDATION_REQUEST_PREDEPLOY = 0x0000BBdDc7CE488642fb579F8B00f3a590007251;
    /// @dev Suggested gas stipend for contract receiving ETH to perform a few
    /// storage reads and writes, but low enough to prevent griefing.
    uint256 internal constant GAS_STIPEND_NO_GRIEF = 100_000;
    uint256 private constant VALIDATOR_PUBKEY_LENGTH = 48;

    //--------------------------------------------------------------------------------------
    //-----------------------------  CONSTRUCTOR  --------------------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Constructor
     * @param _liquidityPool The address of the liquidity pool
     * @param _etherFiNodesManager The address of the etherFi nodes manager
     * @param _eigenPodManager The address of the eigenpod manager
     * @param _delegationManager The address of the delegation manager
     */
    constructor(address _liquidityPool, address _etherFiNodesManager, address _eigenPodManager, address _delegationManager) {
        liquidityPool = ILiquidityPool(_liquidityPool);
        etherFiNodesManager = IEtherFiNodesManager(_etherFiNodesManager);
        eigenPodManager = IEigenPodManager(_eigenPodManager);
        delegationManager = IDelegationManager(_delegationManager);
    }

    //--------------------------------------------------------------------------------------
    //-----------------------------  FALLBACK  --------------------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Fallback function to receive ETH
     * @dev Legacy flows may send ETH with non-empty calldata.
     */
    fallback() external payable {}

    receive() external payable {}

    /// @notice Authorize one exact registration or consolidation for a podless validator.
    /// @param pubkeyHash The manager's hash of the 48-byte BLS public key.
    /// @param payloadHash Keccak-256 of the entire request. This binds fields outside the proof
    ///        including the VRF root and sweep threshold, or the consolidation destination.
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
        if (
            payload.length != PQ_REQUEST_LENGTH || bytes8(payload[:8]) == 0
                || bytes32(payload[48:80]) == 0
        ) {
            revert InvalidPQRegistration();
        }
        // The proof does not cover the VRF root, and Izar has no request to change it. A validator
        // with an empty root could never propose.
        if (bytes32(payload[88:120]) == 0 && bytes8(payload[120:128]) == 0) {
            revert EmptyPQVRFRoot();
        }
        uint16 threshold = uint16(bytes2(payload[128:130]));
        if (threshold < MIN_SWEEP_THRESHOLD_ETH || threshold > MAX_SWEEP_THRESHOLD_ETH) {
            revert InvalidPQThreshold();
        }

        bytes32 pubkeyHash = _pubkeyHash(payload[:48]);
        payloadHash = _consumePQApproval(pubkeyHash, payload);
        _pqStorage().registered[pubkeyHash] = true;
        _checkPQCode(pqVerifier, pqVerifierCodeHash);
        _submitPQ(payload);
        // Emit only after the queue has accepted the request.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PQRegistrationSubmitted(pubkeyHash, payloadHash);
    }

    /// @notice Queue an Izar consolidation into a different linked, podless validator.
    /// @dev The Safe verifies the target's finalized registration and remaining capacity first.
    ///      A validator that has submitted a registration can never be a source: the move would
    ///      replace its registration, and every source pointing at it would exit at the fork.
    function requestPQConsolidation(bytes calldata payload) external returns (bytes32 payloadHash) {
        if (msg.sender != address(this)) revert InvalidCaller();
        if (
            payload.length != 128 || bytes32(payload[48:80]) != 0 || bytes8(payload[:8]) == 0
                || bytes8(payload[80:88]) == 0
        ) revert InvalidPQConsolidation();

        bytes32 source = _pubkeyHash(payload[:48]);
        bytes32 target = _pubkeyHash(payload[80:]);
        IEtherFiNode destination = etherFiNodesManager.etherFiNodeFromPubkeyHash(target);
        if (source == target || address(destination) == address(0)) {
            revert InvalidPQConsolidation();
        }
        if (
            etherFiNodesManager.withdrawalCredentialTarget(address(destination))
                != address(destination)
        ) revert InvalidPQConsolidation();

        _checkNotPQRegistered(source);

        payloadHash = _consumePQApproval(source, payload);
        EtherFiNodesManager manager = EtherFiNodesManager(address(etherFiNodesManager));
        // Reserve the maximum amount the destination could accept at the fork.
        manager.rateLimiter()
            .consume(
                manager.CONSOLIDATION_REQUEST_LIMIT_ID(), uint64(MAX_SWEEP_THRESHOLD_ETH) * 1 gwei
            );
        _submitPQ(payload);
        // forge-lint: disable-next-line(reentrancy-events)
        emit PQConsolidationSubmitted(source, target, payloadHash);
    }

    /// @dev Both request types replace the same consensus record. Require explicit revocation
    ///      before authorizing a replacement, even when changing request type.
    function _consumePQApproval(bytes32 pubkeyHash, bytes calldata payload)
        private
        returns (bytes32 payloadHash)
    {
        payloadHash = keccak256(payload);
        PQApproval storage approval = _pqStorage().approvals[pubkeyHash];
        if (approval.payloadHash == 0) revert NoPQApproval();
        if (approval.submitted) revert PQAlreadySubmitted();
        if (approval.payloadHash != payloadHash) revert PQPayloadMismatch();
        _checkPQDeadline(approval.deadline);
        _checkPQValidator(pubkeyHash);
        approval.submitted = true;
    }

    function _submitPQ(bytes calldata payload) private {
        _checkPQCode(pqQueue, pqQueueCodeHash);
        bytes memory result = LibCall.callContract(pqQueue, 0, payload);
        if (result.length != 0) revert UnexpectedPQQueueResponse();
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

    function _checkNotPQRegistered(bytes32 source) private view {
        if (_pqStorage().registered[source]) revert PQSourceRegistered();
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

    //--------------------------------------------------------------------------------------
    //---------------------------- OPERATIONAL FUNCTIONS  ----------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Creates a new eigenpod and returns its address. Reverts if a pod already exists for this node.
     * @dev This address is deterministic and you can pre-compute it if necessary.
     * @dev Only the etherFi nodes manager can call this function
     * @return The address of the new eigenpod
     */
    function createEigenPod() external onlyEtherFiNodesManager returns (address) {
        return eigenPodManager.createPod();
    }

    /**
     * @notice Specifies another address with permissions to submit checkpoint and withdrawal credential proofs
     * @param _newProofSubmitter The address of the new proof submitter
     * @dev Only the etherFi nodes manager can call this function
     */
    function setProofSubmitter(address _newProofSubmitter) external onlyEtherFiNodesManager {
        getEigenPod().setProofSubmitter(_newProofSubmitter);
    }

    /**
     * @notice Starts an eigenlayer checkpoint proof. Once a checkpoint is started, it must be completed
     * @dev Only the etherFi nodes manager can call this function
     */
    function startCheckpoint() external onlyEtherFiNodesManager {
        bool revertIfNoBalance = true; // protect from wasting gas if checkpoint will not increase shares
        getEigenPod().startCheckpoint(revertIfNoBalance);
    }

    /**
     * @notice Submits a subset of proofs for the currently active checkpoint
     * @param balanceContainerProof The balance container proof
     * @param proofs The proofs to submit
     * @dev Only the etherFi nodes manager can call this function
     */
    function verifyCheckpointProofs(BeaconChainProofs.BalanceContainerProof calldata balanceContainerProof, BeaconChainProofs.BalanceProof[] calldata proofs) external onlyEtherFiNodesManager {
        getEigenPod().verifyCheckpointProofs(balanceContainerProof, proofs);
    }

    /**
     * @notice Transfers any funds held by the node to the liquidity pool.
     * @dev Under normal operations it is not expected for eth to accumulate in the nodes,
     *      this is just to handle any exceptional cases such as someone sending directly to the node.
     * @return balance The balance of the node
     */
    function sweepFunds() external onlyEtherFiNodesManager returns (uint256 balance) {
        return _sweepToLiquidityPool();
    }

    /**
     * @notice Requests an execution layer triggered withdrawal from eigenlayer.
     * @param requests The requests to request the withdrawal with
     * @dev Only the etherFi nodes manager can call this function
     */
    function requestExecutionLayerTriggeredWithdrawal(IEigenPod.WithdrawalRequest[] calldata requests) external payable onlyEtherFiNodesManager {
        IEigenPod pod = getEigenPod();
        if (address(pod) != address(0)) {
            pod.requestWithdrawal{value: msg.value}(requests);
            return;
        }

        // No pod: this node is the validators' withdrawal address, so it must call the predeploy itself
        uint256 fee = _predeployFee(WITHDRAWAL_REQUEST_PREDEPLOY);
        for (uint256 i = 0; i < requests.length; i++) {
            _callPredeploy(WITHDRAWAL_REQUEST_PREDEPLOY, abi.encodePacked(requests[i].pubkey, requests[i].amountGwei), fee);

            bytes32 pubkeyHash = _pubkeyHash(requests[i].pubkey);
            if (requests[i].amountGwei == 0) {
                emit ExitRequested(pubkeyHash);
            } else {
                emit WithdrawalRequested(pubkeyHash, requests[i].amountGwei);
            }
        }
    }

    /**
     * @notice Requests an execution layer triggered consolidation from eigenlayer.
     * @param requests The requests to request the consolidation with
     * @dev Only the etherFi nodes manager can call this function
     */
    function requestConsolidation(IEigenPod.ConsolidationRequest[] calldata requests) external payable onlyEtherFiNodesManager {
        IEigenPod pod = getEigenPod();
        if (address(pod) != address(0)) {
            pod.requestConsolidation{value: msg.value}(requests);
            return;
        }

        // No pod: this node is the validators' withdrawal address, so it must call the predeploy itself
        uint256 fee = _predeployFee(CONSOLIDATION_REQUEST_PREDEPLOY);
        for (uint256 i = 0; i < requests.length; i++) {
            _callPredeploy(CONSOLIDATION_REQUEST_PREDEPLOY, bytes.concat(requests[i].srcPubkey, requests[i].targetPubkey), fee);

            bytes32 srcPubkeyHash = _pubkeyHash(requests[i].srcPubkey);
            bytes32 targetPubkeyHash = _pubkeyHash(requests[i].targetPubkey);
            if (srcPubkeyHash == targetPubkeyHash) {
                emit SwitchToCompoundingRequested(srcPubkeyHash);
            } else {
                // An ordinary move exits the source, which also strands validators pointing at it.
                _checkNotPQRegistered(srcPubkeyHash);
                emit ConsolidationRequested(srcPubkeyHash, targetPubkeyHash);
            }
        }
    }

    //--------------------------------------------------------------------------------------
    //------------------------------- WITHDRAWAL FUNCTIONS  --------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Convenience function to queue a beaconETH withdrawal from eigenlayer.
     * @param amount The amount of beaconETH to withdraw
     * @dev You must wait EIGENLAYER_WITHDRAWAL_DELAY_BLOCKS before claiming.
     *      It is fine to queue a withdrawal before validators have finished exiting on the beacon chain.
     * @return withdrawalRoot The withdrawal root
     */
    function queueETHWithdrawal(uint256 amount) external onlyEtherFiNodesManager returns (bytes32 withdrawalRoot) {

        // beacon eth is always 1 to 1 with deposit shares
        uint256[] memory depositShares = new uint256[](1);
        depositShares[0] = amount;
        IStrategy[] memory strategies = new IStrategy[](1);
        strategies[0] = IStrategy(BEACON_ETH_STRATEGY_ADDRESS);

        IDelegationManagerTypes.QueuedWithdrawalParams[] memory paramsArray = new IDelegationManagerTypes.QueuedWithdrawalParams[](1);
        paramsArray[0] = IDelegationManagerTypes.QueuedWithdrawalParams({
            strategies: strategies, // beacon eth
            depositShares: depositShares,
            __deprecated_withdrawer: address(this)
        });

        return delegationManager.queueWithdrawals(paramsArray)[0];
    }


    /**
     * @notice Completes all queued beaconETH withdrawals that are currently claimable.
     * @param receiveAsTokens Whether to receive the withdrawals as tokens
     * @dev Note that since the node is usually delegated to an operator,
     *      most of the time this should be called with "receiveAsTokens" = true because
     *      receiving shares while delegated will simply redelegate the shares.
     * @return balance The balance of the node
     */
    function completeQueuedETHWithdrawals(bool receiveAsTokens) external onlyEtherFiNodesManager returns (uint256 balance) {

        // because we are just dealing with beacon eth we don't need to populate the tokens[] array
        IERC20[] memory tokens = new IERC20[](1);

        bool anyWithdrawalsCompleted = false;
        (IDelegationManager.Withdrawal[] memory queuedWithdrawals, ) = delegationManager.getQueuedWithdrawals(address(this));
        for (uint256 i = 0; i < queuedWithdrawals.length; i++) {

            // skip this withdrawal if not enough time has passed or if it is not a simple beaconETH withdrawal
            uint32 slashableUntil = queuedWithdrawals[i].startBlock + EIGENLAYER_WITHDRAWAL_DELAY_BLOCKS;
            if (uint32(block.number) <= slashableUntil) continue;
            if (queuedWithdrawals[i].strategies.length != 1) continue;
            if (queuedWithdrawals[i].strategies[0] != IStrategy(BEACON_ETH_STRATEGY_ADDRESS)) continue;

            delegationManager.completeQueuedWithdrawal(queuedWithdrawals[i], tokens, receiveAsTokens);
            anyWithdrawalsCompleted = true;
        }
        if (!anyWithdrawalsCompleted) revert NoCompleteableWithdrawals(); // bad dev experience if function completes but nothing happened

        return _sweepToLiquidityPool();
    }

    /**
     * @notice Queues a withdrawal from eigenlayer.
     * @param params The parameters to queue the withdrawal with
     * @dev You must wait EIGENLAYER_WITHDRAWAL_DELAY_BLOCKS before claiming.
     *      For the general case of queuing a beaconETH withdrawal you can use queueETHWithdrawal instead.
     * @return withdrawalRoots The withdrawal roots
     */
    function queueWithdrawals(IDelegationManager.QueuedWithdrawalParams[] calldata params) external onlyEtherFiNodesManager returns (bytes32[] memory withdrawalRoots) {
        return delegationManager.queueWithdrawals(params);
    }

    /**
     * @notice Completes an arbitrary withdrawal from eigenlayer.
     * @param withdrawals The withdrawals to complete
     * @param tokens The tokens to complete the withdrawals with
     * @param receiveAsTokens Whether to receive the withdrawals as tokens
     * @dev For the general case of claiming beaconETH withdrawals you can use completeQueuedETHWithdrawals instead.
     *      Any ETH that lands on this node as a result of the completion is auto-swept to the liquidity pool;
     *      the swept amount is returned so the manager can emit FundsTransferred at the wrapper level too.
     * @return balance The balance of the node
     */
    function completeQueuedWithdrawals(
        IDelegationManager.Withdrawal[] calldata withdrawals,
        IERC20[][] calldata tokens,
        bool[] calldata receiveAsTokens
    ) external onlyEtherFiNodesManager returns (uint256 balance) {
        delegationManager.completeQueuedWithdrawals(withdrawals, tokens, receiveAsTokens);
        return _sweepToLiquidityPool();
    }

    //--------------------------------------------------------------------------------------
    //-------------------------------- CALL FORWARDING  ------------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Forwards a call to the eigenpod
     * @param data The data to forward
     * @dev Only the etherFi nodes manager can call this function
     * @return The result of the call
     */
    function forwardEigenPodCall(bytes calldata data) external onlyEtherFiNodesManager returns (bytes memory) {
        // callContract will revert if targeting an EOA so it is safe if getEigenPod() returns the zero address
        return LibCall.callContract(address(getEigenPod()), 0, data);
    }

    /**
     * @notice Forwards a call to an external contract
     * @param to The address of the external contract
     * @param data The data to forward
     * @dev Only the etherFi nodes manager can call this function
     * @return The result of the call
     */
    function forwardExternalCall(address to, bytes calldata data) external onlyEtherFiNodesManager returns (bytes memory) {
        // Only the approved entry points may submit EIP-8483 payloads.
        if (to == pqQueue) revert ForwardedCallNotAllowed();
        // A node's pod is fixed at instantiation, and the credential resolver treats pod-or-no-pod as
        // immutable. Block createPod()/stake() on the EigenPodManager from ever being forwarded here:
        // otherwise a whitelisted forwarding entry could attach a pod to a funded pod-less node and
        // silently flip its withdrawal-credential resolution from node to pod.
        if (to == address(eigenPodManager) && data.length >= 4) {
            bytes4 selector = bytes4(data[:4]);
            if (selector == IEigenPodManager.createPod.selector || selector == IEigenPodManager.stake.selector) {
                revert ForwardedCallNotAllowed();
            }
        }
        return LibCall.callContract(to, 0, data);
    }

    //--------------------------------------------------------------------------------------
    //-----------------------------  INTERNAL FUNCTIONS  -----------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Permanently retires this node's EigenPod, ending its restaking.
     * @dev Only the etherFi nodes manager can call this function. The node is the pod owner,
     *      which is who EigenLayer requires as the caller.
     */
    function disablePod() external onlyEtherFiNodesManager {
        eigenPodManager.disablePod();
    }

    /**
     * @notice Sweeps all remaining ETH out of this node's retired EigenPod to the liquidity pool.
     * @dev Only the etherFi nodes manager can call this function. Only callable once the pod
     *      has been retired via disablePod().
     * @return balance The amount forwarded to the liquidity pool
     */
    function withdrawDisabledPodETH() external onlyEtherFiNodesManager returns (uint256 balance) {
        // A pod-less node has nothing to withdraw. The call already reverts (a void call to the
        // zero address), but assert explicitly so the failure is a clear NoEigenPod rather than an
        // opaque low-level revert.
        IEigenPod pod = getEigenPod();
        if (address(pod) == address(0)) revert NoEigenPod();
        pod.withdrawDisabledPodETH(address(this));
        return _sweepToLiquidityPool();
    }

    /// @dev Reads the current fee from an EIP-7002/7251 predeploy, matching EigenPod._getFee
    function _predeployFee(address predeploy) private view returns (uint256) {
        (bool ok, bytes memory result) = predeploy.staticcall("");
        if (!ok || result.length != 32) revert FeeQueryFailed();
        return uint256(bytes32(result));
    }

    /// @dev EIP-7251 takes 96 bytes total, which a 47-byte source and 49-byte target also satisfy,
    ///      so the predeploy alone cannot reject a malformed pair.
    function _pubkeyHash(bytes calldata pubkey) private pure returns (bytes32) {
        if (pubkey.length != VALIDATOR_PUBKEY_LENGTH) revert InvalidPubKeyLength();
        return sha256(abi.encodePacked(pubkey, bytes16(0)));
    }

    /// @dev Submits one request to an EIP-7002/7251 predeploy, paying the per-request fee
    function _callPredeploy(address predeploy, bytes memory callData, uint256 fee) private {
        (bool ok, ) = predeploy.call{value: fee}(callData);
        if (!ok) revert PredeployFailed();
    }

    /**
     * @notice Forwards the lesser of (node balance, liquidityPool.totalValueOutOfLp()) to the liquidity pool.
     * @dev Shared by sweepFunds and completeQueued*Withdrawals.
     * @return balance The balance of the node
     */
    function _sweepToLiquidityPool() private returns (uint256 balance) {
        uint256 contractBalance = address(this).balance;
        uint256 totalValueOutOfLp = liquidityPool.totalValueOutOfLp();
        balance = contractBalance < totalValueOutOfLp ? contractBalance : totalValueOutOfLp;
        if (balance > 0) {
            (bool sent, ) = payable(address(liquidityPool)).call{value: balance, gas: GAS_STIPEND_NO_GRIEF}("");
            if (!sent) revert TransferFailed();
            emit FundsTransferred(address(liquidityPool), balance);
        }
    }

    //--------------------------------------------------------------------------------------
    //-----------------------------  GETTERS  --------------------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Returns the associated eigenpod or the zero address if it is not created yet.
     * @dev `EigenPodManager.getPod()` is not used because it returns the deterministic address regardless of if it exists
     * @return The associated eigenpod
     */
    function getEigenPod() public view returns (IEigenPod) {
        return eigenPodManager.ownerToPod(address(this));
    }

    /**
     * @notice Returns the current EIP-7002 withdrawal request fee for this node's validators.
     * @dev Reads the pod when there is one, otherwise the predeploy directly.
     * @return The fee per request
     */
    function getWithdrawalRequestFee() public view returns (uint256) {
        IEigenPod pod = getEigenPod();
        if (address(pod) != address(0)) return pod.getWithdrawalRequestFee();
        return _predeployFee(WITHDRAWAL_REQUEST_PREDEPLOY);
    }

    /**
     * @notice Returns the current EIP-7251 consolidation request fee for this node's validators.
     * @dev Reads the pod when there is one, otherwise the predeploy directly.
     * @return The fee per request
     */
    function getConsolidationRequestFee() public view returns (uint256) {
        IEigenPod pod = getEigenPod();
        if (address(pod) != address(0)) return pod.getConsolidationRequestFee();
        return _predeployFee(CONSOLIDATION_REQUEST_PREDEPLOY);
    }

    //--------------------------------------------------------------------------------------
    //-----------------------------------  MODIFIERS  --------------------------------------
    //--------------------------------------------------------------------------------------
    /**
     * @notice Modifier to only allow the etherFi nodes manager to call a function
     * @dev Only the etherFi nodes manager can call this function
     */
    modifier onlyEtherFiNodesManager() {
        if (msg.sender != address(etherFiNodesManager)) revert InvalidCaller();
        _;
    }

}
