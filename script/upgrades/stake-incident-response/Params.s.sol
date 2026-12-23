// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {console2} from "forge-std/console2.sol";
import {Utils, ICreate2Factory} from "@scripts/utils/utils.sol";

// core
import {EETH as EETHToken} from "@etherfi/core/EETH.sol";
import {WeETH as WeETHToken} from "@etherfi/core/WeETH.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {ILiquidityPool} from "@etherfi/core/interfaces/ILiquidityPool.sol";
// deposits
import {Liquifier} from "@etherfi/deposits/Liquifier.sol";
import {ILiquifier} from "@etherfi/deposits/interfaces/ILiquifier.sol";
import {LiquifierStuckWithdrawalRecovery} from "@etherfi/deposits/LiquifierStuckWithdrawalRecovery.sol";
import {LiquidRefer} from "@etherfi/deposits/LiquidRefer.sol";
// governance
import {Blacklister} from "@etherfi/governance/Blacklister.sol";
import {EtherFiRateLimiter} from "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import {RolesLibrary} from "@etherfi/governance/utils/RolesLibrary.sol";
// membership
import {MembershipManager} from "@etherfi/archive/membership/MembershipManager.sol";
// oracle
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {IEtherFiAdmin} from "@etherfi/oracle/interfaces/IEtherFiAdmin.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
// restaking
import {EtherFiRestaker} from "@etherfi/restaking/EtherFiRestaker.sol";
// rewards
import {CumulativeMerkleRewardsDistributor} from "@etherfi/rewards/CumulativeMerkleRewardsDistributor.sol";
// staking
import {AuctionManager} from "@etherfi/staking/AuctionManager.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {NodeOperatorManager} from "@etherfi/staking/NodeOperatorManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
// withdrawals
import {EtherFiRedemptionManager} from "@etherfi/withdrawals/EtherFiRedemptionManager.sol";
import {IEtherFiRedemptionManager} from "@etherfi/withdrawals/interfaces/IEtherFiRedemptionManager.sol";
import {PriorityWithdrawalQueue} from "@etherfi/withdrawals/PriorityWithdrawalQueue.sol";
import {WeETHWithdrawAdapter} from "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";
import {WithdrawRequestNFT} from "@etherfi/withdrawals/WithdrawRequestNFT.sol";

/**
 * Stake incident-response upgrade: shared addresses, parameters and implementation recipes.
 *
 * Covers PR #503 and its stacked PRs (#507, #508, #512 to #521) plus PR #509 (validator funding).
 * Deploy.s.sol, Transactions.s.sol and the fork test all inherit this contract, so every value
 * below is read identically by each of them.
 *
 * Edit only the PARAMETERS section. Everything else is either a fixed mainnet address or derived.
 */
abstract contract StakeIncidentResponseParams is Utils {
    // =====================================================================================
    // =================================== PARAMETERS ======================================
    // =====================================================================================
    // Every value here is an ASSUMED default, picked so the scripts and the fork test run end to
    // end. Review each one before deploying. README.md has the same list as a table.

    /// Release commit. Seeds the CREATE2 salt of every implementation and the timelock batch
    /// salts. Assumed: head of PR #509 when these scripts were written. Set it to the commit that
    /// is actually deployed.
    bytes20 internal constant RELEASE_COMMIT = bytes20(hex"341e74c8593a25327ef65cda9201aad719fa6935");

    /// On-call Safe (3 of 8) that becomes a SUPER_GUARDIAN_ROLE holder: indefinite pause, unpause,
    /// unpauseUntil and blacklist management on every upgraded contract. UNKNOWN: no 3-of-8 Safe
    /// is recorded in this repo. Left at address(0); Transactions.s.sol refuses to write the
    /// upgrade batch until it is set here or through the ON_CALL_SAFE environment variable.
    address internal constant ON_CALL_SAFE = address(0);

    /// Remove the 1-of-6 exec guardian Safe from SUPER_GUARDIAN_ROLE in the upgrade batch (#503
    /// rollout step 1). It keeps GUARDIAN_ROLE (timed pauses only).
    bool internal constant REVOKE_EXEC_GUARDIAN_SUPER_GUARDIAN = true;

    /// Also remove the operating multisig (4 of 7) from SUPER_GUARDIAN_ROLE. Assumed false: it
    /// stays a second super guardian, so pausing and unpausing never depend on one Safe. Set to
    /// true if the on-call Safe must be the only super guardian.
    bool internal constant REVOKE_OPERATING_MULTISIG_SUPER_GUARDIAN = false;

    /// Run the Liquifier stuck-withdrawal recovery (#508) in its own upgrade-timelock batch
    /// instead of inside the main upgrade batch. Assumed false (one batch, as #503 lists it). If
    /// any of the 32 withdrawals fails at execution (for example a frozen cbETH staker), the
    /// whole batch it sits in reverts; true keeps that failure away from the main upgrade.
    bool internal constant SEPARATE_LIQUIFIER_RECOVERY_BATCH = false;

    /// EtherFiOracle.setPauseUntilDuration (operating timelock). The oracle has no timed pause
    /// before this upgrade, so its duration is 0 and a guardian pause would last the 8 hour
    /// minimum. Assumed 1 day: covers one full report period.
    uint256 internal constant ORACLE_PAUSE_UNTIL_DURATION = 1 days;

    /// Target pauseUntilDuration for the other PausableUntil proxies. Defaults equal the live
    /// values read on 2026-12-23 (block 26692520), so the operating batch skips them. Change one
    /// and the operating batch sets it. Bounds: 8 hours to 30 days.
    uint256 internal constant PAUSE_UNTIL_EETH = 8 hours;                     // live 28800
    uint256 internal constant PAUSE_UNTIL_WEETH = 8 hours;                    // live 28800
    uint256 internal constant PAUSE_UNTIL_LIQUIDITY_POOL = 1 days;            // live 86400
    uint256 internal constant PAUSE_UNTIL_LIQUIFIER = 1 days;                 // live 86400
    uint256 internal constant PAUSE_UNTIL_ETHERFI_RESTAKER = 2 days;          // live 172800
    uint256 internal constant PAUSE_UNTIL_CUMULATIVE_MERKLE_REWARDS = 2 days; // live 172800
    uint256 internal constant PAUSE_UNTIL_WITHDRAW_REQUEST_NFT = 1 days;      // live 86400
    uint256 internal constant PAUSE_UNTIL_REDEMPTION_MANAGER = 1 days;        // live 86400
    uint256 internal constant PAUSE_UNTIL_PRIORITY_WITHDRAWAL_QUEUE = 1 days; // live 86400
    uint256 internal constant PAUSE_UNTIL_WEETH_WITHDRAW_ADAPTER = 1 days;    // live 86400
    uint256 internal constant PAUSE_UNTIL_AUCTION_MANAGER = 2 days;           // live 172800
    uint256 internal constant PAUSE_UNTIL_ETHERFI_NODES_MANAGER = 2 days;     // live 172800

    /// EtherFiAdmin.updateMaxValidatorFundingAmountPerDay (operating multisig, #509). It is 0
    /// after the upgrade, which only means the oracle funds no validators. Assumed 20,000 ETH,
    /// the placeholder in script/upgrades/validator-funding/ValidatorFundingUpgrade.s.sol. The
    /// production cap is a decision for the protocol owners.
    uint256 internal constant VALIDATOR_FUNDING_CAP_PER_DAY = 20_000 ether;

    /// Liquifier.updateQuoteStEthWithCurve (operating multisig, #519). Live value is false.
    bool internal constant QUOTE_STETH_WITH_CURVE = true;

    /// Liquifier.setStEthParDepositor(account, true) for each entry: 1:1 stETH deposits (#519).
    /// Adding is loosening, so these ride the operating timelock batch. Assumed empty: partners
    /// are added later. Whitelist only addresses that deposit for themselves.
    function stEthParDepositors() internal pure virtual returns (address[] memory list) {
        list = new address[](0);
    }

    struct CustomStEthFee {
        address account;
        uint16 feeInBps;
    }

    /// EtherFiRedemptionManager.setCustomStEthFee(account, feeInBps) for each entry (#512, #518).
    /// A fee below the live default stETH exit fee goes in the operating timelock batch; equal or
    /// higher goes to the operating multisig. Assumed empty.
    function customStEthFees() internal pure virtual returns (CustomStEthFee[] memory list) {
        list = new CustomStEthFee[](0);
    }

    struct PendingApprovalTask {
        bytes32 reportHash;
        uint256[] validators;
    }

    /// Pre-upgrade validator approval tasks to invalidate (#509). A task created before the
    /// upgrade can be neither executed nor invalidated after it, so before the upgrade executes,
    /// ops either runs each pending task or lists it here. Read them from ValidatorApprovalTaskCreated
    /// events without a matching ValidatorApprovalTaskCompleted or ...Invalidated. Assumed empty.
    function pendingApprovalTasksToInvalidate() internal pure virtual returns (PendingApprovalTask[] memory list) {
        list = new PendingApprovalTask[](0);
    }

    // =====================================================================================
    // ============================ END OF PARAMETERS ======================================
    // =====================================================================================

    // ----- Addresses not in Deployed.s.sol -----
    address internal constant BLACKLISTER = 0x5585996E7cFE95f2D99e61168B8b35C66Ff99B18;
    address internal constant LIQUID_REFER = 0x1d536713E681B3679f6201f0aD0f83d79eff3ede;
    /// LiquidRefer owner, read live 2026-12-23. The live LiquidRefer impl only lets the owner upgrade.
    address internal constant LIQUID_REFER_OWNER = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
    /// 1-of-6 Safe, threshold read live 2026-12-23.
    address internal constant EXEC_GUARDIAN_SAFE = 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3;
    address internal constant GUARDIAN_HYPERNATIVE = 0x9AF1298993DC1f397973C62A5D47a284CF76844D;

    // ----- Live role holders, RoleRegistry.roleHolders read 2026-12-23 (block 26692520) -----
    // RoleRegistry owner: UPGRADE_TIMELOCK, so only the upgrade timelock can grant or revoke.
    // UPGRADE_TIMELOCK_ROLE:        UPGRADE_TIMELOCK
    // OPERATION_TIMELOCK_ROLE:      OPERATING_TIMELOCK
    // OPERATION_MULTISIG_ROLE:      ETHERFI_OPERATING_ADMIN (4 of 7)
    // SUPER_GUARDIAN_ROLE:          ETHERFI_OPERATING_ADMIN, EXEC_GUARDIAN_SAFE (1 of 6)
    // GUARDIAN_ROLE:                GUARDIAN_HYPERNATIVE (EOA), ETHERFI_OPERATING_ADMIN, EXEC_GUARDIAN_SAFE
    // ORACLE_OPERATIONS_ROLE:       0x62A44D2493AfC2B25B51b01706Ed7Ea10cF80e34, ETHERFI_OPERATING_ADMIN
    // HOUSEKEEPING_OPERATIONS_ROLE: 0x67E10B7764A99165665557B3E6cF24555bfC88c3, ETHERFI_OPERATING_ADMIN
    // EXECUTOR_OPERATIONS_ROLE:     0xe09D681299230404b509597206535cb3398f8Dd7, ETHERFI_OPERATING_ADMIN
    // EIGENPOD_OPERATIONS_ROLE:     0xd55df81BE2Db8d2424ffE90a5E2b8Ecb0C71886a, ETHERFI_OPERATING_ADMIN
    // Timelocks: upgrade minDelay 10 days (proposer and executor ETHERFI_UPGRADE_ADMIN, 6 of 10);
    // operating minDelay 2 days (proposer and executor ETHERFI_OPERATING_ADMIN).
    bytes32 internal constant SUPER_GUARDIAN_ROLE = keccak256("SUPER_GUARDIAN_ROLE");

    // ----- CREATE2 factory used by every previous upgrade (script/upgrades/security-upgrades) -----
    ICreate2Factory internal constant FACTORY = ICreate2Factory(0x356d1B83970CeF2018F2c9337cDdb67dff5AEF99);

    bytes32 internal constant DEPLOY_SALT = keccak256(abi.encode("stake-incident-response", RELEASE_COMMIT));
    bytes32 internal constant UPGRADE_BATCH_SALT = keccak256(abi.encode("stake-incident-response/upgrade", RELEASE_COMMIT));
    bytes32 internal constant RECOVERY_BATCH_SALT = keccak256(abi.encode("stake-incident-response/liquifier-recovery", RELEASE_COMMIT));
    bytes32 internal constant OPERATING_BATCH_SALT = keccak256(abi.encode("stake-incident-response/operating", RELEASE_COMMIT));

    string internal constant OUT_DIR = "script/upgrades/stake-incident-response";
    string internal constant DEPLOYMENTS_FILE = "script/upgrades/stake-incident-response/deployments.json";

    // =====================================================================================
    // ============================ IMPLEMENTATION RECIPES =================================
    // =====================================================================================

    /// Every implementation this upgrade deploys. LIQUIFIER_RECOVERY is the one-shot #508
    /// implementation; LIQUID_REFER_IMPL is upgraded by its owner Safe, not a timelock.
    enum Impl {
        BLACKLISTER,
        EETH,
        WEETH,
        LIQUIDITY_POOL,
        LIQUIFIER,
        LIQUIFIER_RECOVERY,
        ETHERFI_RESTAKER,
        CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR,
        WITHDRAW_REQUEST_NFT,
        ETHERFI_REDEMPTION_MANAGER,
        PRIORITY_WITHDRAWAL_QUEUE,
        WEETH_WITHDRAW_ADAPTER,
        AUCTION_MANAGER,
        ETHERFI_NODES_MANAGER,
        ETHERFI_ORACLE,
        NODE_OPERATOR_MANAGER,
        ETHERFI_RATE_LIMITER,
        MEMBERSHIP_MANAGER,
        STAKING_MANAGER,
        ETHERFI_ADMIN,
        LIQUID_REFER_IMPL
    }

    uint256 internal constant IMPL_COUNT = 21;

    function implName(Impl id) public pure returns (string memory) {
        string[21] memory names = [
            "Blacklister",
            "EETH",
            "WeETH",
            "LiquidityPool",
            "Liquifier",
            "LiquifierStuckWithdrawalRecovery",
            "EtherFiRestaker",
            "CumulativeMerkleRewardsDistributor",
            "WithdrawRequestNFT",
            "EtherFiRedemptionManager",
            "PriorityWithdrawalQueue",
            "WeETHWithdrawAdapter",
            "AuctionManager",
            "EtherFiNodesManager",
            "EtherFiOracle",
            "NodeOperatorManager",
            "EtherFiRateLimiter",
            "MembershipManager",
            "StakingManager",
            "EtherFiAdmin",
            "LiquidRefer"
        ];
        return names[uint256(id)];
    }

    /// The live proxy each implementation is installed behind.
    function proxyOf(Impl id) public pure returns (address) {
        address[21] memory proxies = [
            BLACKLISTER,
            EETH,
            WEETH,
            LIQUIDITY_POOL,
            LIQUIFIER,
            LIQUIFIER,
            ETHERFI_RESTAKER,
            CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR,
            WITHDRAW_REQUEST_NFT,
            ETHERFI_REDEMPTION_MANAGER,
            PRIORITY_WITHDRAWAL_QUEUE,
            WEETH_WITHDRAW_ADAPTER,
            AUCTION_MANAGER,
            ETHERFI_NODES_MANAGER,
            ETHERFI_ORACLE,
            NODE_OPERATOR_MANAGER,
            ETHERFI_RATE_LIMITER,
            MEMBERSHIP_MANAGER,
            STAKING_MANAGER,
            ETHERFI_ADMIN,
            LIQUID_REFER
        ];
        return proxies[uint256(id)];
    }

    /// Creation code plus constructor arguments for `id`. Every argument is read from the live
    /// proxy's immutables (so the new implementation keeps the deployed wiring) and checked
    /// against the expected mainnet address where one exists. Deploy.s.sol deploys this exact
    /// initcode through CREATE2; Transactions.s.sol rebuilds it and checks the deployed address.
    function initCode(Impl id) public view returns (bytes memory) {
        if (id == Impl.BLACKLISTER) return _blacklisterInit();
        if (id == Impl.EETH) return _eEthInit();
        if (id == Impl.WEETH) return _weEthInit();
        if (id == Impl.LIQUIDITY_POOL) return _liquidityPoolInit();
        if (id == Impl.LIQUIFIER) return _liquifierInit(false);
        if (id == Impl.LIQUIFIER_RECOVERY) return _liquifierInit(true);
        if (id == Impl.ETHERFI_RESTAKER) return _restakerInit();
        if (id == Impl.CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR) return _cmrdInit();
        if (id == Impl.WITHDRAW_REQUEST_NFT) return _withdrawRequestNftInit();
        if (id == Impl.ETHERFI_REDEMPTION_MANAGER) return _redemptionManagerInit();
        if (id == Impl.PRIORITY_WITHDRAWAL_QUEUE) return _priorityQueueInit();
        if (id == Impl.WEETH_WITHDRAW_ADAPTER) return _weEthWithdrawAdapterInit();
        if (id == Impl.AUCTION_MANAGER) return _auctionManagerInit();
        if (id == Impl.ETHERFI_NODES_MANAGER) return _nodesManagerInit();
        if (id == Impl.ETHERFI_ORACLE) return _oracleInit();
        if (id == Impl.NODE_OPERATOR_MANAGER) return _nodeOperatorManagerInit();
        if (id == Impl.ETHERFI_RATE_LIMITER) return _rateLimiterInit();
        if (id == Impl.MEMBERSHIP_MANAGER) return _membershipManagerInit();
        if (id == Impl.STAKING_MANAGER) return _stakingManagerInit();
        if (id == Impl.ETHERFI_ADMIN) return _adminInit();
        return _liquidReferInit();
    }

    function _expect(address actual, address expected, string memory what) internal pure {
        require(actual == expected, string.concat("live immutable mismatch: ", what));
    }

    function _registryOf(address proxy) internal view returns (address r) {
        r = address(RolesLibrary(proxy).roleRegistry());
        _expect(r, ROLE_REGISTRY, "roleRegistry");
    }

    function _blacklisterInit() internal view returns (bytes memory) {
        return abi.encodePacked(type(Blacklister).creationCode, abi.encode(_registryOf(BLACKLISTER)));
    }

    function _eEthInit() internal view returns (bytes memory) {
        EETHToken t = EETHToken(EETH);
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "EETH.liquidityPool");
        _expect(address(t.blacklister()), BLACKLISTER, "EETH.blacklister");
        _expect(address(t.rateLimiter()), ETHERFI_RATE_LIMITER, "EETH.rateLimiter");
        return abi.encodePacked(
            type(EETHToken).creationCode,
            abi.encode(address(t.liquidityPool()), _registryOf(EETH), address(t.blacklister()), address(t.rateLimiter()))
        );
    }

    function _weEthInit() internal view returns (bytes memory) {
        WeETHToken t = WeETHToken(WEETH);
        _expect(address(t.eETH()), EETH, "WeETH.eETH");
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "WeETH.liquidityPool");
        _expect(address(t.blacklister()), BLACKLISTER, "WeETH.blacklister");
        return abi.encodePacked(
            type(WeETHToken).creationCode,
            abi.encode(address(t.eETH()), address(t.liquidityPool()), _registryOf(WEETH), address(t.blacklister()))
        );
    }

    function _liquidityPoolInit() internal view returns (bytes memory) {
        LiquidityPool t = LiquidityPool(payable(LIQUIDITY_POOL));
        ILiquidityPool.ConstructorAddresses memory a = ILiquidityPool.ConstructorAddresses({
            stakingManager: address(t.stakingManager()),
            nodesManager: address(t.nodesManager()),
            eETH: address(t.eETH()),
            withdrawRequestNFT: address(t.withdrawRequestNFT()),
            liquifier: address(t.liquifier()),
            etherFiRedemptionManager: address(t.etherFiRedemptionManager()),
            roleRegistry: _registryOf(LIQUIDITY_POOL),
            priorityWithdrawalQueue: address(t.priorityWithdrawalQueue()),
            blacklister: address(t.blacklister()),
            etherFiAdminContract: t.etherFiAdminContract()
        });
        _expect(a.stakingManager, STAKING_MANAGER, "LP.stakingManager");
        _expect(a.nodesManager, ETHERFI_NODES_MANAGER, "LP.nodesManager");
        _expect(a.eETH, EETH, "LP.eETH");
        _expect(a.withdrawRequestNFT, WITHDRAW_REQUEST_NFT, "LP.withdrawRequestNFT");
        _expect(a.liquifier, LIQUIFIER, "LP.liquifier");
        _expect(a.etherFiRedemptionManager, ETHERFI_REDEMPTION_MANAGER, "LP.etherFiRedemptionManager");
        _expect(a.priorityWithdrawalQueue, PRIORITY_WITHDRAWAL_QUEUE, "LP.priorityWithdrawalQueue");
        _expect(a.blacklister, BLACKLISTER, "LP.blacklister");
        _expect(a.etherFiAdminContract, ETHERFI_ADMIN, "LP.etherFiAdminContract");
        return abi.encodePacked(type(LiquidityPool).creationCode, abi.encode(a));
    }

    function _liquifierInit(bool recovery) internal view returns (bytes memory) {
        Liquifier t = Liquifier(payable(LIQUIFIER));
        ILiquifier.ConstructorAddresses memory a = ILiquifier.ConstructorAddresses({
            liquidityPool: address(t.liquidityPool()),
            lidoWithdrawalQueue: address(t.lidoWithdrawalQueue()),
            lido: address(t.lido()),
            stEth_Eth_Pool: address(t.stEth_Eth_Pool()),
            roleRegistry: _registryOf(LIQUIFIER),
            stEthPriceFeed: address(t.stEthPriceFeed()),
            blacklister: address(t.blacklister()),
            etherfiRestaker: t.etherfiRestaker(),
            l1SyncPool: t.l1SyncPool()
        });
        _expect(a.liquidityPool, LIQUIDITY_POOL, "Liquifier.liquidityPool");
        _expect(a.lidoWithdrawalQueue, LIDO_WITHDRAWAL_QUEUE, "Liquifier.lidoWithdrawalQueue");
        _expect(a.lido, STETH, "Liquifier.lido");
        _expect(a.blacklister, BLACKLISTER, "Liquifier.blacklister");
        _expect(a.etherfiRestaker, ETHERFI_RESTAKER, "Liquifier.etherfiRestaker");
        _expect(a.l1SyncPool, ETHERFI_L1_SYNC_POOL_ETH, "Liquifier.l1SyncPool");
        bytes memory args = abi.encode(
            a, t.minDiscountRateInBps(), t.stalePriceWindow(), t.maxPriceDeviationInBps(), t.maxPriceThreshold()
        );
        return recovery
            ? abi.encodePacked(type(LiquifierStuckWithdrawalRecovery).creationCode, args)
            : abi.encodePacked(type(Liquifier).creationCode, args);
    }

    function _restakerInit() internal view returns (bytes memory) {
        EtherFiRestaker t = EtherFiRestaker(payable(ETHERFI_RESTAKER));
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "Restaker.liquidityPool");
        _expect(address(t.liquifier()), LIQUIFIER, "Restaker.liquifier");
        _expect(address(t.rewardsCoordinator()), EIGENLAYER_REWARDS_COORDINATOR, "Restaker.rewardsCoordinator");
        _expect(t.etherFiRedemptionManager(), ETHERFI_REDEMPTION_MANAGER, "Restaker.etherFiRedemptionManager");
        _expect(address(t.rateLimiter()), ETHERFI_RATE_LIMITER, "Restaker.rateLimiter");
        _expect(address(t.eigenLayerStrategyManager()), EIGENLAYER_STRATEGY_MANAGER, "Restaker.strategyManager");
        _expect(address(t.eigenLayerDelegationManager()), EIGENLAYER_DELEGATION_MANAGER, "Restaker.delegationManager");
        return abi.encodePacked(
            type(EtherFiRestaker).creationCode,
            abi.encode(
                address(t.liquidityPool()),
                address(t.liquifier()),
                address(t.rewardsCoordinator()),
                t.etherFiRedemptionManager(),
                _registryOf(ETHERFI_RESTAKER),
                address(t.rateLimiter()),
                address(t.eigenLayerStrategyManager()),
                address(t.eigenLayerDelegationManager())
            )
        );
    }

    function _cmrdInit() internal view returns (bytes memory) {
        return abi.encodePacked(
            type(CumulativeMerkleRewardsDistributor).creationCode,
            abi.encode(_registryOf(CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR))
        );
    }

    function _withdrawRequestNftInit() internal view returns (bytes memory) {
        WithdrawRequestNFT t = WithdrawRequestNFT(payable(WITHDRAW_REQUEST_NFT));
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "WRN.liquidityPool");
        _expect(address(t.blacklister()), BLACKLISTER, "WRN.blacklister");
        _expect(t.etherFiAdmin(), ETHERFI_ADMIN, "WRN.etherFiAdmin");
        return abi.encodePacked(
            type(WithdrawRequestNFT).creationCode,
            abi.encode(address(t.liquidityPool()), _registryOf(WITHDRAW_REQUEST_NFT), address(t.blacklister()), t.etherFiAdmin())
        );
    }

    function _redemptionManagerInit() internal view returns (bytes memory) {
        EtherFiRedemptionManager t = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER));
        IEtherFiRedemptionManager.ConstructorAddresses memory a = IEtherFiRedemptionManager.ConstructorAddresses({
            liquidityPool: address(t.liquidityPool()),
            eEth: address(t.eEth()),
            weEth: address(t.weEth()),
            treasury: t.treasury(),
            roleRegistry: _registryOf(ETHERFI_REDEMPTION_MANAGER),
            etherFiRestaker: address(t.etherFiRestaker()),
            priorityWithdrawalQueue: address(t.priorityWithdrawalQueue()),
            blacklister: address(t.blacklister()),
            stEthPriceFeed: address(t.stEthPriceFeed())
        });
        _expect(a.liquidityPool, LIQUIDITY_POOL, "RM.liquidityPool");
        _expect(a.eEth, EETH, "RM.eEth");
        _expect(a.weEth, WEETH, "RM.weEth");
        _expect(a.etherFiRestaker, ETHERFI_RESTAKER, "RM.etherFiRestaker");
        _expect(a.priorityWithdrawalQueue, PRIORITY_WITHDRAWAL_QUEUE, "RM.priorityWithdrawalQueue");
        _expect(a.blacklister, BLACKLISTER, "RM.blacklister");
        return abi.encodePacked(
            type(EtherFiRedemptionManager).creationCode,
            abi.encode(
                a,
                t.maxExitFeeSplitToTreasuryInBps(),
                t.maxExitFeeInBps(),
                t.maxLowWatermarkInBpsOfTvl(),
                t.stalePriceWindow(),
                t.maxPriceThreshold()
            )
        );
    }

    function _priorityQueueInit() internal view returns (bytes memory) {
        PriorityWithdrawalQueue t = PriorityWithdrawalQueue(payable(PRIORITY_WITHDRAWAL_QUEUE));
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "PWQ.liquidityPool");
        _expect(address(t.eETH()), EETH, "PWQ.eETH");
        _expect(address(t.weETH()), WEETH, "PWQ.weETH");
        _expect(address(t.blacklister()), BLACKLISTER, "PWQ.blacklister");
        return abi.encodePacked(
            type(PriorityWithdrawalQueue).creationCode,
            abi.encode(
                address(t.liquidityPool()),
                address(t.eETH()),
                address(t.weETH()),
                address(t.blacklister()),
                _registryOf(PRIORITY_WITHDRAWAL_QUEUE),
                t.minDelay()
            )
        );
    }

    function _weEthWithdrawAdapterInit() internal view returns (bytes memory) {
        WeETHWithdrawAdapter t = WeETHWithdrawAdapter(WEETH_WITHDRAW_ADAPTER);
        _expect(address(t.weETH()), WEETH, "WWA.weETH");
        _expect(address(t.eETH()), EETH, "WWA.eETH");
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "WWA.liquidityPool");
        _expect(address(t.blacklister()), BLACKLISTER, "WWA.blacklister");
        return abi.encodePacked(
            type(WeETHWithdrawAdapter).creationCode,
            abi.encode(
                address(t.weETH()),
                address(t.eETH()),
                address(t.liquidityPool()),
                _registryOf(WEETH_WITHDRAW_ADAPTER),
                address(t.blacklister())
            )
        );
    }

    function _auctionManagerInit() internal view returns (bytes memory) {
        AuctionManager t = AuctionManager(AUCTION_MANAGER);
        _expect(address(t.blacklister()), BLACKLISTER, "AM.blacklister");
        _expect(address(t.nodeOperatorManager()), NODE_OPERATOR_MANAGER, "AM.nodeOperatorManager");
        _expect(t.stakingManagerContractAddress(), STAKING_MANAGER, "AM.stakingManager");
        return abi.encodePacked(
            type(AuctionManager).creationCode,
            abi.encode(
                _registryOf(AUCTION_MANAGER),
                address(t.blacklister()),
                address(t.nodeOperatorManager()),
                t.stakingManagerContractAddress(),
                t.treasury()
            )
        );
    }

    function _nodesManagerInit() internal view returns (bytes memory) {
        EtherFiNodesManager t = EtherFiNodesManager(payable(ETHERFI_NODES_MANAGER));
        _expect(address(t.stakingManager()), STAKING_MANAGER, "ENM.stakingManager");
        _expect(address(t.rateLimiter()), ETHERFI_RATE_LIMITER, "ENM.rateLimiter");
        return abi.encodePacked(
            type(EtherFiNodesManager).creationCode,
            abi.encode(address(t.stakingManager()), _registryOf(ETHERFI_NODES_MANAGER), address(t.rateLimiter()))
        );
    }

    function _oracleInit() internal view returns (bytes memory) {
        EtherFiOracle t = EtherFiOracle(ETHERFI_ORACLE);
        _expect(address(t.etherFiAdmin()), ETHERFI_ADMIN, "Oracle.etherFiAdmin");
        return abi.encodePacked(
            type(EtherFiOracle).creationCode,
            abi.encode(t.minQuorumSize(), address(t.etherFiAdmin()), _registryOf(ETHERFI_ORACLE))
        );
    }

    function _nodeOperatorManagerInit() internal view returns (bytes memory) {
        NodeOperatorManager t = NodeOperatorManager(NODE_OPERATOR_MANAGER);
        _expect(t.auctionManagerContractAddress(), AUCTION_MANAGER, "NOM.auctionManager");
        return abi.encodePacked(
            type(NodeOperatorManager).creationCode,
            abi.encode(_registryOf(NODE_OPERATOR_MANAGER), t.auctionManagerContractAddress())
        );
    }

    function _rateLimiterInit() internal view returns (bytes memory) {
        EtherFiRateLimiter t = EtherFiRateLimiter(ETHERFI_RATE_LIMITER);
        _expect(t.eETH(), EETH, "RateLimiter.eETH");
        _expect(t.weETH(), WEETH, "RateLimiter.weETH");
        return abi.encodePacked(
            type(EtherFiRateLimiter).creationCode, abi.encode(_registryOf(ETHERFI_RATE_LIMITER), t.eETH(), t.weETH())
        );
    }

    function _membershipManagerInit() internal view returns (bytes memory) {
        MembershipManager t = MembershipManager(payable(MEMBERSHIP_MANAGER));
        _expect(address(t.eETH()), EETH, "MM.eETH");
        _expect(address(t.liquidityPool()), LIQUIDITY_POOL, "MM.liquidityPool");
        _expect(address(t.membershipNFT()), MEMBERSHIP_NFT, "MM.membershipNFT");
        _expect(address(t.blacklister()), BLACKLISTER, "MM.blacklister");
        return abi.encodePacked(
            type(MembershipManager).creationCode,
            abi.encode(
                address(t.eETH()),
                address(t.liquidityPool()),
                address(t.membershipNFT()),
                _registryOf(MEMBERSHIP_MANAGER),
                address(t.blacklister())
            )
        );
    }

    function _stakingManagerInit() internal view returns (bytes memory) {
        StakingManager t = StakingManager(STAKING_MANAGER);
        _expect(t.liquidityPool(), LIQUIDITY_POOL, "SM.liquidityPool");
        _expect(address(t.etherFiNodesManager()), ETHERFI_NODES_MANAGER, "SM.etherFiNodesManager");
        _expect(address(t.depositContractEth2()), ETH2_DEPOSIT_CONTRACT, "SM.depositContract");
        _expect(address(t.auctionManager()), AUCTION_MANAGER, "SM.auctionManager");
        _expect(address(t.etherFiNodeBeacon()), ETHERFI_NODE_BEACON, "SM.etherFiNodeBeacon");
        return abi.encodePacked(
            type(StakingManager).creationCode,
            abi.encode(
                t.liquidityPool(),
                address(t.etherFiNodesManager()),
                address(t.depositContractEth2()),
                address(t.auctionManager()),
                address(t.etherFiNodeBeacon()),
                _registryOf(STAKING_MANAGER)
            )
        );
    }

    function _adminInit() internal view returns (bytes memory) {
        EtherFiAdmin t = EtherFiAdmin(ETHERFI_ADMIN);
        IEtherFiAdmin.ConstructorAddresses memory a = IEtherFiAdmin.ConstructorAddresses({
            etherFiOracle: address(t.etherFiOracle()),
            stakingManager: address(t.stakingManager()),
            auctionManager: address(t.auctionManager()),
            etherFiNodesManager: address(t.etherFiNodesManager()),
            liquidityPool: address(t.liquidityPool()),
            withdrawRequestNft: address(t.withdrawRequestNft()),
            roleRegistry: _registryOf(ETHERFI_ADMIN),
            priorityWithdrawalQueue: address(t.priorityWithdrawalQueue())
        });
        _expect(a.etherFiOracle, ETHERFI_ORACLE, "Admin.etherFiOracle");
        _expect(a.stakingManager, STAKING_MANAGER, "Admin.stakingManager");
        _expect(a.auctionManager, AUCTION_MANAGER, "Admin.auctionManager");
        _expect(a.etherFiNodesManager, ETHERFI_NODES_MANAGER, "Admin.etherFiNodesManager");
        _expect(a.liquidityPool, LIQUIDITY_POOL, "Admin.liquidityPool");
        _expect(a.withdrawRequestNft, WITHDRAW_REQUEST_NFT, "Admin.withdrawRequestNft");
        _expect(a.priorityWithdrawalQueue, PRIORITY_WITHDRAWAL_QUEUE, "Admin.priorityWithdrawalQueue");
        return abi.encodePacked(
            type(EtherFiAdmin).creationCode,
            abi.encode(
                a,
                t.maxAcceptableRebaseAprInBps(),
                t.maxValidatorTaskBatchSize(),
                t.staleOracleReportBlockWindow(),
                t.maxAcceptableFinalizedWithdrawalAmountPerDay(),
                t.maxNumberOfRequestsToFinalizePerReport()
            )
        );
    }

    /// The live LiquidRefer impl has no RoleRegistry; the new one takes it as its only argument (#514).
    function _liquidReferInit() internal pure returns (bytes memory) {
        return abi.encodePacked(type(LiquidRefer).creationCode, abi.encode(ROLE_REGISTRY));
    }

    /// CREATE2 address of `id` for this release, from the current build and live arguments.
    function predictedAddress(Impl id) public view returns (address) {
        return FACTORY.computeAddress(DEPLOY_SALT, initCode(id));
    }

    /// Deploys (or reuses) every implementation through the CREATE2 factory. Deploy.s.sol runs it
    /// under broadcast; the fork test runs the same code.
    function deployAll() public returns (address[21] memory impls) {
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            Impl id = Impl(i);
            impls[i] = deploy(implName(id), "", initCode(id), DEPLOY_SALT, false, FACTORY);
            require(impls[i].code.length > 0, string.concat("no code at ", implName(id)));
            console2.log(string.concat(implName(id), " impl:"), impls[i]);
        }
    }

    // =====================================================================================
    // ========================== DEPLOYMENTS FILE (JSON) ==================================
    // =====================================================================================

    function readDeployments() public view returns (address[21] memory impls) {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/", DEPLOYMENTS_FILE));
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            impls[i] = vm.parseJsonAddress(json, string.concat(".", implName(Impl(i))));
        }
    }
}
