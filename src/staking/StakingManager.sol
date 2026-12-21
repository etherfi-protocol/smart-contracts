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
    uint256 public constant MAX_VALIDATOR_SIZE_WEI = 2048 ether;
    uint256 public constant MIN_FUNDING_AMOUNT = 1 ether;
    uint256 public constant VALIDATOR_PUBKEY_LENGTH = 48;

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
     * @notice Deposits ETH to linked validators: the leg after the 1 ETH deposit, and any top-up after that
     * @param fundings The pubkey and amount for each deposit
     * @dev This function guarantees the deposit names our own credentials: the pubkey must be
     *      linked to an EtherFiNode, and the credentials are derived here from that node. It cannot
     *      see the beacon chain, so two checks rest with the off-chain callers:
     *      - The beacon chain keeps the credentials of a pubkey's first processed deposit. Fund a
     *        pubkey only if the beacon chain (registry or first pending deposit) shows exactly these
     *        credentials, so a key front-run with other credentials is never funded.
     *      - Deposits carry a zeroed signature. The beacon chain checks a signature only when the
     *        deposit creates the validator, and drops an invalid one with its ETH. Fund a pubkey only
     *        if it is already in the beacon validator registry with our credentials, or if the
     *        caller has verified the signature of the 1 ETH deposit queued ahead of this one.
     */
    function fundValidators(ValidatorFunding[] calldata fundings) external payable {
        if (msg.sender != liquidityPool) revert InvalidCaller();

        bytes memory signature = new bytes(96);
        uint256 total = 0;
        for (uint256 i = 0; i < fundings.length; i++) {
            uint256 amount = fundings[i].amount;
            if (amount < MIN_FUNDING_AMOUNT || amount > MAX_VALIDATOR_SIZE_WEI || amount % 1 gwei != 0) revert InvalidFundingAmount();
            total += amount;

            bytes32 pubkeyHash = calculateValidatorPubkeyHash(fundings[i].publicKey);
            bytes memory withdrawalCredentials = _withdrawalCredentials(pubkeyHash);
            bytes32 depositDataRoot = generateDepositDataRoot(fundings[i].publicKey, signature, withdrawalCredentials, amount);
            depositContractEth2.deposit{value: amount}(fundings[i].publicKey, withdrawalCredentials, signature, depositDataRoot);

            // Emitted after the deposit on purpose: off-chain ledgers pair each event with the
            // DepositEvent just before it. The only external call is the beacon deposit contract.
            // forge-lint: disable-next-line(reentrancy-events)
            emit validatorConfirmed(pubkeyHash, liquidityPool, liquidityPool, fundings[i].publicKey);
            // forge-lint: disable-next-line(reentrancy-events)
            emit ValidatorFunded(pubkeyHash, amount);
        }

        if (total != msg.value) revert IncorrectFundingValue();
    }

    //---------------------------------------------------------------------------
    //--------------------- ADMIN FUNCTIONS  ------------------------------------
    //---------------------------------------------------------------------------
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

    //---------------------------------------------------------------------------
    //-----------------------------  INTERNAL FUNCTIONS  -------------------------
    //---------------------------------------------------------------------------
    /**
     * @notice Authorizes the upgrade of the implementation contract
     * @param newImplementation the address of the new implementation contract
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyUpgradeTimelock {}

    /**
     * @notice Returns the withdrawal credentials baked into a linked validator at creation
     * @param pubkeyHash The validator's pubkey hash
     * @dev Resolves the target directly rather than through withdrawalCredentialTarget so a
     *      deposit is never blocked if the pod was retired after creation: the credentials are the
     *      same pod/node address regardless of retirement (disablePod changes the pod's restaking
     *      status, not its address). The PodRetired guard belongs on initial creation only.
     *      Not manager.getEigenPod: its _validateNode rejects a legacy node missing from
     *      deployedEtherFiNodes, stranding the 1 ETH leg.
     */
    function _withdrawalCredentials(bytes32 pubkeyHash) internal view returns (bytes memory) {
        IEtherFiNode etherFiNode = etherFiNodesManager.etherFiNodeFromPubkeyHash(pubkeyHash);
        if (address(etherFiNode) == address(0x0)) revert UnlinkedPubkey();
        address credentialTarget = address(etherFiNode.getEigenPod());
        if (credentialTarget == address(0)) credentialTarget = address(etherFiNode);
        return etherFiNodesManager.addressToCompoundingWithdrawalCredentials(credentialTarget);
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
