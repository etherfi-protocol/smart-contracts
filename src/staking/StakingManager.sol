// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import "@openzeppelin-upgradeable/contracts/proxy/beacon/IBeaconUpgradeable.sol";
import "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

import "@etherfi/staking/interfaces/IAuctionManager.sol";
import "@etherfi/staking/interfaces/IStakingManager.sol";
import "@etherfi/interfaces/IDepositContract.sol";
import "@etherfi/staking/interfaces/IEtherFiNode.sol";
import "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import "@etherfi/staking/libraries/DepositDataRootGenerator.sol";
import "@etherfi/governance/utils/RolesLibrary.sol";
import "@etherfi/governance/utils/DeprecatedOZOwnable.sol";
import "@etherfi/governance/utils/DeprecatedOZPausable.sol";
import "@etherfi/governance/utils/DeprecatedOZReentrancyGuard.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {LibCall} from "solady/utils/LibCall.sol";

contract StakingManager is
    Initializable,
    IStakingManager,
    IBeaconUpgradeable,
    DeprecatedOZOwnable,
    DeprecatedOZPausable,
    DeprecatedOZReentrancyGuard,
    UUPSUpgradeable,
    RolesLibrary
{
    //---------------------------------------------------------------------------
    //-----------------------------  Storage  -----------------------------------
    //---------------------------------------------------------------------------
    LegacyStakingManagerState legacyState; // all legacy state in this contract has been deprecated
    mapping(address => bool) public deployedEtherFiNodes;
    mapping(bytes32 => ValidatorCreationStatus) public validatorCreationStatus;
    address public pqQueue; // EIP-8483 registration queue, zero until `setPQQueue`
    address public pqDepositContract; // EIP-8394 deposit contract, zero until `setPQDepositContract`

    //---------------------------------------------------------------------------
    //-----------------------------  IMMUTABLES  ---------------------------------
    //---------------------------------------------------------------------------
    address public immutable liquidityPool;
    IEtherFiNodesManager public immutable etherFiNodesManager;
    IDepositContract public immutable depositContractEth2;
    IAuctionManager public immutable auctionManager;
    UpgradeableBeacon public immutable etherFiNodeBeacon;

    //---------------------------------------------------------------------------
    //-----------------------------  CONSTANTS  ---------------------------------
    //---------------------------------------------------------------------------
    uint256 public constant INITIAL_DEPOSIT_AMOUNT = 1 ether;
    uint256 public constant MIN_VALIDATOR_SIZE_WEI = 32 ether;
    uint256 public constant MAX_VALIDATOR_SIZE_WEI = 2048 ether;
    uint256 public constant VALIDATOR_PUBKEY_LENGTH = 48;
    uint256 public constant MIN_PQ_VALIDATOR_SIZE_WEI = 32 ether;
    uint256 public constant MAX_PQ_VALIDATOR_SIZE_WEI = 8192 ether;
    bytes32 public constant PQ_DEPOSIT_LIMIT_ID = keccak256("PQ_DEPOSIT_LIMIT_ID");
    bytes1 private constant PQ_DEPOSIT_TAG = 0x07;

    //-------------------------------------------------------------------------
    //-----------------------------  CONSTRUCTOR  ----------------------------
    //-------------------------------------------------------------------------
    /**
     * @notice Constructor
     * @param _liquidityPool The address of the liquidity pool
     * @param _etherFiNodesManager The address of the etherfi nodes manager
     * @param _ethDepositContract The address of the eth deposit contract
     * @param _auctionManager The address of the auction manager
     * @param _etherFiNodeBeacon The address of the etherfi node beacon
     * @param _roleRegistry The address of the role registry
     */
    constructor(
        address _liquidityPool,
        address _etherFiNodesManager,
        address _ethDepositContract,
        address _auctionManager,
        address _etherFiNodeBeacon,
        address _roleRegistry
    ) RolesLibrary(_roleRegistry) {
        liquidityPool = _liquidityPool;
        etherFiNodesManager = IEtherFiNodesManager(_etherFiNodesManager);
        depositContractEth2 = IDepositContract(_ethDepositContract);
        auctionManager = IAuctionManager(_auctionManager);
        etherFiNodeBeacon = UpgradeableBeacon(_etherFiNodeBeacon);

        _disableInitializers();
    }

    //---------------------------------------------------------------------------
    //------------------------- OPERATIONAL FUNCTIONS  ----------------------------
    //---------------------------------------------------------------------------
    /**
     * @notice Invalidates a registered beacon validator
     * @param depositData The deposit data of the validator to invalidate
     * @param bidId The bid id of the validator to invalidate
     * @param etherFiNode The address of the etherfi node to invalidate the validator for
     */
    function invalidateRegisteredBeaconValidator(DepositData calldata depositData, uint256 bidId, address etherFiNode) external onlyOracleOperations {
        bytes32 validatorCreationDataHash = keccak256(abi.encode(depositData.publicKey, depositData.signature, depositData.depositDataRoot, depositData.ipfsHashForEncryptedValidatorKey, bidId, etherFiNode));
        if (validatorCreationStatus[validatorCreationDataHash] != ValidatorCreationStatus.REGISTERED) revert InvalidValidatorCreationStatus();
        validatorCreationStatus[validatorCreationDataHash] = ValidatorCreationStatus.INVALIDATED;
        emit ValidatorCreationStatusUpdated(depositData, bidId, etherFiNode, validatorCreationDataHash, ValidatorCreationStatus.INVALIDATED);
    }

    /**
     * @notice Creates a new proxy instance of the etherFiNode withdrawal safe contract.
     * @param _createEigenPod Whether to create an associated eigenPod contract.
     * @return The address of the new etherFiNode
     */
    function instantiateEtherFiNode(bool _createEigenPod) external onlyExecutorOperations returns (address) {
        BeaconProxy proxy = new BeaconProxy(address(etherFiNodeBeacon), "");
        address node = address(proxy);

        deployedEtherFiNodes[node] = true;
        emit EtherFiNodeDeployed(node);

        if (_createEigenPod) {
            etherFiNodesManager.createEigenPod(node);
        }

        return node;
    }

    /**
     * @notice Sends 1 eth to deposit contract to create the validator.
     * @param depositData The deposit data of the validator to create
     * @param bidIds The bid ids of the validator to create
     * @param etherFiNode The address of the etherfi node to create the validator for
     */
    function createBeaconValidators(DepositData[] calldata depositData, uint256[] calldata bidIds, address etherFiNode) external payable {
        if (msg.sender != liquidityPool) revert InvalidCaller();
        if (depositData.length != bidIds.length) revert InvalidDepositData();

        for (uint256 i = 0; i < depositData.length; i++) {
            DepositData memory d = depositData[i];
            bytes32 validatorCreationDataHash = keccak256(abi.encode(d.publicKey, d.signature, d.depositDataRoot, d.ipfsHashForEncryptedValidatorKey, bidIds[i], etherFiNode));
            if (validatorCreationStatus[validatorCreationDataHash] != ValidatorCreationStatus.REGISTERED) revert InvalidValidatorCreationStatus();

            bytes memory withdrawalCredentials = etherFiNodesManager.addressToCompoundingWithdrawalCredentials(etherFiNodesManager.withdrawalCredentialTarget(etherFiNode));
            bytes32 computedDataRoot = generateDepositDataRoot(d.publicKey, d.signature, withdrawalCredentials, INITIAL_DEPOSIT_AMOUNT);
            if (computedDataRoot != d.depositDataRoot) revert IncorrectBeaconRoot();

            validatorCreationStatus[validatorCreationDataHash] = ValidatorCreationStatus.CONFIRMED;
            auctionManager.updateSelectedBidInformation(bidIds[i]);

            // Link the pubkey to a node. Will revert if this pubkey is already registered to a different target
            etherFiNodesManager.linkPubkeyToNode(d.publicKey, etherFiNode, bidIds[i]);

            // Deposit to the Beacon Chain
            depositContractEth2.deposit{value: INITIAL_DEPOSIT_AMOUNT}(d.publicKey, withdrawalCredentials, d.signature, computedDataRoot);

            bytes32 pubkeyHash = calculateValidatorPubkeyHash(d.publicKey);
            emit validatorCreated(pubkeyHash, etherFiNode, d.publicKey);
            emit linkLegacyValidatorId(pubkeyHash, bidIds[i]); // can remove this once we fully transition to pubkeys

            // legacy event for compatibility with existing tooling
            emit ValidatorRegistered(auctionManager.getBidOwner(bidIds[i]), address(liquidityPool), address(liquidityPool), bidIds[i], d.publicKey, d.ipfsHashForEncryptedValidatorKey);
            emit ValidatorCreationStatusUpdated(d, bidIds[i], etherFiNode, validatorCreationDataHash, ValidatorCreationStatus.CONFIRMED);
        }
    }

    /**
     * @notice Registers the beacon validators data for later confirmation from the oracle before the 1eth deposit
     * @param depositData The deposit data of the validator to register
     * @param bidIds The bid ids of the validator to register
     * @param etherFiNode The address of the etherfi node to register the validator for
     */
    function registerBeaconValidators(DepositData[] calldata depositData, uint256[] calldata bidIds, address etherFiNode) external {
        if (msg.sender != liquidityPool) revert InvalidCaller();
        if (depositData.length != bidIds.length) revert InvalidDepositData();
        if (!deployedEtherFiNodes[etherFiNode]) revert InvalidEtherFiNode();

        // process each 1 eth deposit to create validators for later verification from oracle
        for (uint256 i = 0; i < depositData.length; i++) {

            // claim the bid
            if (!auctionManager.isBidActive(bidIds[i])) revert InactiveBid();

            // verify deposit root
            bytes memory withdrawalCredentials = etherFiNodesManager.addressToCompoundingWithdrawalCredentials(etherFiNodesManager.withdrawalCredentialTarget(etherFiNode));
            bytes32 computedDataRoot = generateDepositDataRoot(depositData[i].publicKey, depositData[i].signature, withdrawalCredentials, INITIAL_DEPOSIT_AMOUNT);
            if (computedDataRoot != depositData[i].depositDataRoot) revert IncorrectBeaconRoot();

            bytes32 validatorCreationDataHash = keccak256(abi.encode(depositData[i].publicKey, depositData[i].signature, depositData[i].depositDataRoot, depositData[i].ipfsHashForEncryptedValidatorKey, bidIds[i], etherFiNode));
            if (validatorCreationStatus[validatorCreationDataHash] != ValidatorCreationStatus.NOT_REGISTERED) revert InvalidValidatorCreationStatus();
            validatorCreationStatus[validatorCreationDataHash] = ValidatorCreationStatus.REGISTERED;
            emit ValidatorCreationStatusUpdated(depositData[i], bidIds[i], etherFiNode, validatorCreationDataHash, ValidatorCreationStatus.REGISTERED);
        }
    }

    /**
     * @notice Sends remaining eth to activate validators created by "createBeaconValidators"
     * @param depositData The deposit data of the validator to confirm and fund
     * @param validatorSizeWei The size of the validator to confirm and fund
     * @dev The oracle is expected to have confirmed the withdrawal credentials
     *      note that since this is considered a "validator top up" by the beacon chain,
     *      the signatures are not actually verified by the beacon chain, as key ownership was
     *      already proved during the previous deposit. The "deposit data root" i.e. (checksum) however must be valid.
     *      The caller can use generateDepositDataRoot() to generate a valid root.
     */
    function confirmAndFundBeaconValidators(DepositData[] calldata depositData, uint256 validatorSizeWei) external payable {
        if (msg.sender != liquidityPool) revert InvalidCaller();
        if (validatorSizeWei < MIN_VALIDATOR_SIZE_WEI || validatorSizeWei > MAX_VALIDATOR_SIZE_WEI) revert InvalidValidatorSize();

        // we already deposited the initial amount to create the validators in createBeaconValidators()
        uint256 remainingDeposit = validatorSizeWei - INITIAL_DEPOSIT_AMOUNT;

        for (uint256 i = 0; i < depositData.length; i++) {

            // check that withdrawal credentials for pubkey match what we originally intended
            // It is expected that the oracle will not call the function for any key that was front-run by a malicious operator
            bytes32 pubkeyHash = calculateValidatorPubkeyHash(depositData[i].publicKey);
            IEtherFiNode etherFiNode = etherFiNodesManager.etherFiNodeFromPubkeyHash(pubkeyHash);
            if (address(etherFiNode) == address(0x0)) revert UnlinkedPubkey();

            // verify deposit root. Resolve the target directly rather than through
            // withdrawalCredentialTarget so a top-up is never blocked if the pod was retired between
            // creation and this confirmation: the credentials must match those baked at creation,
            // which is the same pod/node address regardless of retirement (disablePod changes the
            // pod's restaking status, not its address). The PodRetired guard belongs on initial
            // creation only, which still goes through the checked resolver.
            // Not manager.getEigenPod: its _validateNode rejects a legacy node missing from
            // deployedEtherFiNodes, stranding the 1 ETH leg.
            address credentialTarget = address(IEtherFiNode(etherFiNode).getEigenPod());
            if (credentialTarget == address(0)) credentialTarget = address(etherFiNode);
            bytes memory withdrawalCredentials = etherFiNodesManager.addressToCompoundingWithdrawalCredentials(credentialTarget);
            bytes32 computedDataRoot = generateDepositDataRoot(depositData[i].publicKey, depositData[i].signature, withdrawalCredentials, remainingDeposit);
            if (computedDataRoot != depositData[i].depositDataRoot) revert IncorrectBeaconRoot();

            // Deposit the remaining eth to the validator
            depositContractEth2.deposit{value: remainingDeposit}(depositData[i].publicKey, withdrawalCredentials, depositData[i].signature, computedDataRoot);

            emit validatorConfirmed(pubkeyHash, liquidityPool, liquidityPool, depositData[i].publicKey);
        }
    }

    /**
     * @notice Links the XMSS key a node is registering, so it can be used for withdrawals after Izar
     * @param xmssKey The 40-byte XMSS public key from the Safe-approved registration
     * @dev Only a node can call this, and only for itself. Izar requests pad the key to 48 bytes
     *      with leading zeros, so no BLS key can be linked here. The hash doubles as the legacy id
     *      because the key has no bid of its own, and `etherfiNodeAddress` resolves it either way.
     */
    function linkXMSSKey(bytes calldata xmssKey) external {
        if (!deployedEtherFiNodes[msg.sender]) revert InvalidCaller();
        bytes memory pubkey = bytes.concat(bytes8(0), xmssKey);
        bytes32 pubkeyHash = calculateValidatorPubkeyHash(pubkey);
        // A repeat registration can keep the key and change only the VRF root or sweep threshold.
        if (address(etherFiNodesManager.etherFiNodeFromPubkeyHash(pubkeyHash)) == msg.sender) return;
        etherFiNodesManager.linkPubkeyToNode(pubkey, msg.sender, uint256(pubkeyHash));
    }

    //---------------------------------------------------------------------------
    //--------------------- ADMIN FUNCTIONS  ------------------------------------
    //---------------------------------------------------------------------------
    /**
     * @notice Registers full validator deposits for the oracle to check before they are funded
     * @param deposits The keys, proofs and amounts of the validators
     * @param bidIds The bid ids of the validators
     * @param etherFiNode The podless node the validators withdraw to
     */
    function registerPQValidators(PQDepositData[] calldata deposits, uint256[] calldata bidIds, address etherFiNode) external {
        if (msg.sender != liquidityPool) revert InvalidCaller();
        if (deposits.length != bidIds.length) revert InvalidDepositData();
        _requirePodlessNode(etherFiNode);

        for (uint256 i = 0; i < deposits.length; i++) {
            if (!auctionManager.isBidActive(bidIds[i])) revert InactiveBid();
            _validatePQDeposit(deposits[i]);
            _updatePQStatus(deposits[i], bidIds[i], etherFiNode, ValidatorCreationStatus.NOT_REGISTERED, ValidatorCreationStatus.REGISTERED);
        }
    }

    /**
     * @notice Creates and fully funds registered validators through the EIP-8394 deposit contract
     * @param deposits The registered keys, proofs and amounts
     * @param bidIds The bid ids of the validators
     * @param etherFiNode The podless node the validators withdraw to
     * @dev No 1 ETH deposit comes first. The key's proof covers the withdrawal address, and the
     *      deposit contract rejects a key that is already in use, so a front-run deposit makes this
     *      call revert and cannot redirect the ETH. Consensus acceptance still needs checking.
     */
    function createPQValidators(PQDepositData[] calldata deposits, uint256[] calldata bidIds, address etherFiNode) external payable {
        if (msg.sender != liquidityPool) revert InvalidCaller();
        if (deposits.length != bidIds.length) revert InvalidDepositData();
        _requirePodlessNode(etherFiNode);
        etherFiNodesManager.rateLimiter().consume(PQ_DEPOSIT_LIMIT_ID, SafeCast.toUint64(msg.value / 1 gwei));

        uint256 total = 0;
        for (uint256 i = 0; i < deposits.length; i++) {
            PQDepositData calldata d = deposits[i];
            total += d.amount;
            _updatePQStatus(d, bidIds[i], etherFiNode, ValidatorCreationStatus.REGISTERED, ValidatorCreationStatus.CONFIRMED);
            auctionManager.updateSelectedBidInformation(bidIds[i]);

            // Izar requests identify a validator by eight zero bytes and its XMSS key.
            bytes memory pubkey = abi.encodePacked(bytes8(0), d.xmssPubkey);
            etherFiNodesManager.linkPubkeyToNode(pubkey, etherFiNode, bidIds[i]);

            bytes memory result = LibCall.callContract(pqDepositContract, d.amount, _pqDepositPayload(d, etherFiNode));
            if (result.length != 0) revert UnexpectedPQDepositResponse();

            bytes32 pubkeyHash = calculateValidatorPubkeyHash(pubkey);
            emit validatorCreated(pubkeyHash, etherFiNode, pubkey);
            emit linkLegacyValidatorId(pubkeyHash, bidIds[i]);
        }
        if (total != msg.value) revert InvalidDepositData();
    }

    /**
     * @notice Cancels a registered deposit that has not been funded
     * @param deposit The registered key, proof and amount
     * @param bidId The bid id of the validator
     * @param etherFiNode The node the validator was registered for
     */
    function invalidateRegisteredPQValidator(PQDepositData calldata deposit, uint256 bidId, address etherFiNode) external onlyOracleOperations {
        _updatePQStatus(deposit, bidId, etherFiNode, ValidatorCreationStatus.REGISTERED, ValidatorCreationStatus.INVALIDATED);
    }

    /**
     * @notice Upgrades the etherfi node
     * @param _newImplementation The new address of the etherfi node
     */
    function upgradeEtherFiNode(address _newImplementation) external onlyUpgradeTimelock {
        if (_newImplementation == address(0)) revert InvalidUpgrade();

        etherFiNodeBeacon.upgradeTo(_newImplementation);
    }

    /**
     * @notice Backfills the addresses of etherFiNodes the protocol has previously deployed
     * @param nodes The addresses of the etherFiNodes to backfill
     */
    function backfillExistingEtherFiNodes(address[] calldata nodes) external onlyOperatingMultisig {
        for (uint256 i = 0; i < nodes.length; i++) {
            address node = nodes[i];
            if (deployedEtherFiNodes[node]) continue; // already linked

            // _validateNode trusts this map, so don't take the caller's word for what a node is.
            // try/catch so an EOA or a contract without the selector fails as InvalidEtherFiNode
            // rather than an opaque empty revert.
            try IEtherFiNode(node).etherFiNodesManager() returns (IEtherFiNodesManager m) {
                if (address(m) != address(etherFiNodesManager)) revert InvalidEtherFiNode();
            } catch {
                revert InvalidEtherFiNode();
            }

            deployedEtherFiNodes[node] = true;
            emit EtherFiNodeDeployed(node);
        }
    }

    /**
     * @notice Sets the EIP-8483 registration queue once Ethereum has deployed it
     * @param queue The address of the queue
     * @dev Nodes call this address with approved payloads, so choosing it carries the same
     *      authority as granting a forwarded call and needs the same timelock. It is final.
     */
    function setPQQueue(address queue) external onlyOperatingTimelock {
        if (pqQueue != address(0) || queue.code.length == 0) revert InvalidPQQueue();
        pqQueue = queue;
        emit PQQueueSet(queue);
    }

    /**
     * @notice Sets the EIP-8394 deposit contract once Ethereum has deployed it
     * @param depositContract The address of the deposit contract
     * @dev Validator deposits send ETH to this address. It is final.
     */
    function setPQDepositContract(address depositContract) external onlyOperatingTimelock {
        if (pqDepositContract != address(0) || depositContract.code.length == 0) revert InvalidPQDepositContract();
        pqDepositContract = depositContract;
        emit PQDepositContractSet(depositContract);
    }

    //---------------------------------------------------------------------------
    //-----------------------------  INTERNAL FUNCTIONS  -------------------------
    //---------------------------------------------------------------------------
    /**
     * @notice Authorizes the upgrade of the implementation contract
     * @param newImplementation the address of the new implementation contract
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyUpgradeTimelock {}

    /// @dev EigenPod credentials are out: EigenLayer has not published Izar support.
    function _requirePodlessNode(address etherFiNode) internal view {
        if (etherFiNodesManager.withdrawalCredentialTarget(etherFiNode) != etherFiNode) revert InvalidEtherFiNode();
    }

    /// @dev The deposit contract checks the proof. These checks catch bad input before funding.
    function _validatePQDeposit(PQDepositData calldata d) internal pure {
        if (d.xmssPubkey.length != 40 || d.vrfRoot.length != 40 || d.proof.length != 2264) revert InvalidDepositData();
        if (d.amount < MIN_PQ_VALIDATOR_SIZE_WEI || d.amount > MAX_PQ_VALIDATOR_SIZE_WEI || d.amount % 1 gwei != 0) revert InvalidDepositData();
    }

    function _updatePQStatus(PQDepositData calldata d, uint256 bidId, address etherFiNode, ValidatorCreationStatus from, ValidatorCreationStatus to) internal {
        bytes32 dataHash = keccak256(abi.encode(d, bidId, etherFiNode));
        if (validatorCreationStatus[dataHash] != from) revert InvalidValidatorCreationStatus();
        validatorCreationStatus[dataHash] = to;
        emit PQValidatorStatusUpdated(dataHash, etherFiNode, bidId, d.amount, to);
    }

    /// @dev Record layout from EIP-8394: key, VRF root, withdrawal address, maximum balance, amount.
    function _pqDepositPayload(PQDepositData calldata d, address etherFiNode) internal pure returns (bytes memory) {
        return abi.encodePacked(
            PQ_DEPOSIT_TAG,
            d.xmssPubkey,
            d.vrfRoot,
            etherFiNode,
            _littleEndianGwei(MAX_PQ_VALIDATOR_SIZE_WEI),
            _littleEndianGwei(d.amount),
            d.proof
        );
    }

    function _littleEndianGwei(uint256 amountWei) internal pure returns (bytes8) {
        uint64 value = SafeCast.toUint64(amountWei / 1 gwei);
        uint64 reversed;
        for (uint256 i = 0; i < 8; i++) {
            reversed = (reversed << 8) | (value & 0xff);
            value >>= 8;
        }
        return bytes8(reversed);
    }

    //---------------------------------------------------------------------------
    //-----------------------------  GETTERS  ------------------------------------
    //---------------------------------------------------------------------------
    /**
     * @notice Fetches the address of the beacon contract for future EtherFiNodes (withdrawal safes)
     * @return the address of the beacon contract
     */
    function getEtherFiNodeBeacon() external view returns (address) {
        return address(etherFiNodeBeacon);
    }

    /**
     * @notice Fetches the address of the implementation contract currently being used by the beacon proxy
     * @return the address of the currently used implementation contract
     */
    function implementation() public view override returns (address) {
        return etherFiNodeBeacon.implementation();
    }

    /**
     * @notice Calculates the pubkey hash of a validator's pubkey as per SSZ spec
     * @param pubkey The pubkey to calculate the hash of
     * @return The hash of the pubkey
     */
    function calculateValidatorPubkeyHash(bytes memory pubkey) public pure returns (bytes32) {
        if (pubkey.length != VALIDATOR_PUBKEY_LENGTH) revert InvalidPubKeyLength();
        return sha256(abi.encodePacked(pubkey, bytes16(0)));
    }

    /**
     * @notice compute deposit_data_root for the provide deposit data
     * @param pubkey The pubkey to generate the deposit data root for
     * @param signature The signature to generate the deposit data root for
     * @param withdrawalCredentials The withdrawal credentials to generate the deposit data root for
     * @param amount The amount to generate the deposit data root for
     * @return The deposit data root
     */
    function generateDepositDataRoot(bytes memory pubkey, bytes memory signature, bytes memory withdrawalCredentials, uint256 amount) public pure returns (bytes32) {
        return depositDataRootGenerator.generateDepositDataRoot(pubkey, signature, withdrawalCredentials, amount);
    }
}
