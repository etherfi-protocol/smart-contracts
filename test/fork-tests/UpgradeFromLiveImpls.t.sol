// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import {Deployed} from "@scripts/deploys/Deployed.s.sol";

import {EETH as EETHToken} from "@etherfi/core/EETH.sol";
import {WeETH} from "@etherfi/core/WeETH.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {ILiquidityPool} from "@etherfi/core/interfaces/ILiquidityPool.sol";
import {Liquifier} from "@etherfi/deposits/Liquifier.sol";
import {ILiquifier} from "@etherfi/deposits/interfaces/ILiquifier.sol";
import {LiquidRefer} from "@etherfi/deposits/LiquidRefer.sol";
import {EtherFiRestaker} from "@etherfi/restaking/EtherFiRestaker.sol";
import {CumulativeMerkleRewardsDistributor} from "@etherfi/rewards/CumulativeMerkleRewardsDistributor.sol";
import {WithdrawRequestNFT} from "@etherfi/withdrawals/WithdrawRequestNFT.sol";
import {EtherFiRedemptionManager} from "@etherfi/withdrawals/EtherFiRedemptionManager.sol";
import {IEtherFiRedemptionManager} from "@etherfi/withdrawals/interfaces/IEtherFiRedemptionManager.sol";
import {PriorityWithdrawalQueue} from "@etherfi/withdrawals/PriorityWithdrawalQueue.sol";
import {WeETHWithdrawAdapter} from "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";
import {AuctionManager} from "@etherfi/staking/AuctionManager.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {NodeOperatorManager} from "@etherfi/staking/NodeOperatorManager.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiRateLimiter} from "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import {Blacklister} from "@etherfi/governance/Blacklister.sol";
import {MembershipManager} from "@etherfi/archive/membership/MembershipManager.sol";

interface IUpgradeTo {
    function upgradeTo(address newImplementation) external;
}

/// @notice Mainnet-fork check that the PR #503 implementations read back the live state of every
///         proxy they replace.
///
/// For each proxy it (1) records the return data of a set of public getters through the LIVE
/// implementation, (2) upgrades to a freshly built #503 implementation through the live
/// authorization path, and (3) re-runs the same getters through the NEW implementation and
/// requires byte-for-byte equal results. A raw slot diff cannot catch a layout shift (upgradeTo
/// never writes application storage); reading the same state through both ABIs can.
///
/// Every assertion is relative (before vs after), so the test runs against the latest block.
/// Constructor arguments for each new implementation are read from the live proxy's own
/// immutable getters, and those getters are part of the before/after comparison, so a mis-wired
/// immutable fails the test.
///
/// Not covered here:
///   - Liquifier's one-shot `upgradeToAndCall(recoveryImpl, recoverStuckWithdrawals)` step: it
///     moves funds by design, so it is tested in LiquifierStuckWithdrawalRecoveryFork.t.sol. This
///     test upgrades the Liquifier straight to its final implementation.
///   - Post-upgrade operations from the rollout (MembershipManager exits/clawback/sweep, Oracle
///     setPauseUntilDuration): they change state on purpose.
///
/// Requires MAINNET_RPC_URL. Latest block; no archive node needed.
contract UpgradeFromLiveImplsTest is Test, Deployed {
    // ERC-7201-style namespaced storage roots (src/governance/utils/Pausable.sol, PausableUntil.sol)
    bytes32 internal constant PAUSABLE_SLOT = 0x78b0b9eaa76f2f3afc4ee6c17ac4a6b5c1dfd190bc39879fb866c5b50b872744;
    bytes32 internal constant PAUSABLE_UNTIL_SLOT = 0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2;

    address internal constant BLACKLISTER = 0x5585996E7cFE95f2D99e61168B8b35C66Ff99B18;
    address internal constant LIQUID_REFER = 0x1d536713E681B3679f6201f0aD0f83d79eff3ede;
    address internal constant LIQUID_ETH_TELLER = 0x9AA79C84b79816ab920bBcE20f8f74557B514734;
    address internal constant LIQUID_USD_TELLER = 0x4DE413a26fC24c3FC27Cc983be70aA9c5C299387;
    address internal constant LIQUID_BTC_TELLER = 0x8Ea0B382D054dbEBeB1d0aE47ee4AC433C730353;
    address internal constant ETH_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address internal constant CBETH = 0xBe9895146f7AF43049ca1c1AE358B0541Ea49704;
    address internal constant WBETH = 0xa2E3356610840701BDf5611a53974510Ae27E2e1;
    address internal constant AAVE_AWEETH = 0xBdfa7b7893081B35Fb54027489e2Bc7A38275129;
    address internal constant GUARDIAN_HYPERNATIVE = 0x9AF1298993DC1f397973C62A5D47a284CF76844D;
    address internal constant EXEC_GUARDIAN_SAFE = 0x427989Bb12f4A390D11e7647d467DeA02b9d2eE3;
    // Validator pubkey linked on mainnet (test/behaviour-tests/pectra-fork-tests/EL-withdrawals.t.sol)
    bytes internal constant PK_80194 = hex"b86cb11d564b29a38cdc8a3f1f9c35e6dcd2d0f85f40da60f745e479ba42b4548c83a2b049cf02277fceaa9b421d0039";

    uint256 internal constant ERM_HAS_CUSTOM_ST_ETH_FEE_SLOT = 252;
    uint256 internal constant ERM_CUSTOM_ST_ETH_FEE_SLOT = 253;
    // OpenZeppelin ERC1967Upgrade._IMPLEMENTATION_SLOT
    bytes32 internal constant ERC1967_IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Probe {
        string label;
        address target;
        bytes data;
        bool mayRevert;
    }

    Probe[] internal probes;
    bytes[] internal before;
    bool[] internal beforeOk;

    /// @dev Proxies on PausableUntil (and therefore Pausable) before and after #503
    address[] internal pausableUntilProxies;
    /// @dev Proxies on Pausable only before #503 (EtherFiOracle moves to PausableUntil in #503)
    address[] internal pausableOnlyProxies;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"));

        pausableUntilProxies.push(EETH);
        pausableUntilProxies.push(WEETH);
        pausableUntilProxies.push(LIQUIDITY_POOL);
        pausableUntilProxies.push(LIQUIFIER);
        pausableUntilProxies.push(ETHERFI_RESTAKER);
        pausableUntilProxies.push(CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR);
        pausableUntilProxies.push(WITHDRAW_REQUEST_NFT);
        pausableUntilProxies.push(ETHERFI_REDEMPTION_MANAGER);
        pausableUntilProxies.push(PRIORITY_WITHDRAWAL_QUEUE);
        pausableUntilProxies.push(WEETH_WITHDRAW_ADAPTER);
        pausableUntilProxies.push(AUCTION_MANAGER);
        pausableUntilProxies.push(ETHERFI_NODES_MANAGER);

        pausableOnlyProxies.push(ETHERFI_ORACLE);
        pausableOnlyProxies.push(NODE_OPERATOR_MANAGER);
        pausableOnlyProxies.push(ETHERFI_RATE_LIMITER);
        pausableOnlyProxies.push(MEMBERSHIP_MANAGER);
    }

    //--------------------------------------------------------------------------------------
    //------------------------------------  TESTS  -----------------------------------------
    //--------------------------------------------------------------------------------------

    /// @notice Upgrades every #503 proxy in one batch, as the 3CP does, and requires every probed
    ///         getter to return the same bytes through the new implementation.
    function test_upgradeFromLiveImpls_preservesGetterState() public {
        _registerProbes();
        _snapshotProbes();
        _upgradeAll();
        _compareProbes();
    }

    /// @notice RedemptionManager appends `hasCustomStEthFee` at slot 252 and `customStEthFeeInBps` at
    ///         slot 253. Both slots must be empty on the live proxy, read empty for every address after
    ///         the upgrade, and actually be the mappings' roots (so the layout claim in #503 holds).
    function test_redemptionManager_customStEthFeeSlotsAreFreshAndCorrect() public {
        address random = makeAddr("random-redeemer");
        bytes32 flagSlot = keccak256(abi.encode(random, ERM_HAS_CUSTOM_ST_ETH_FEE_SLOT));
        bytes32 feeSlot = keccak256(abi.encode(random, ERM_CUSTOM_ST_ETH_FEE_SLOT));

        assertEq(vm.load(ETHERFI_REDEMPTION_MANAGER, bytes32(ERM_HAS_CUSTOM_ST_ETH_FEE_SLOT)), bytes32(0), "ERM slot 252 not empty before upgrade");
        assertEq(vm.load(ETHERFI_REDEMPTION_MANAGER, bytes32(ERM_CUSTOM_ST_ETH_FEE_SLOT)), bytes32(0), "ERM slot 253 not empty before upgrade");
        assertEq(vm.load(ETHERFI_REDEMPTION_MANAGER, flagSlot), bytes32(0), "ERM hasCustomStEthFee entry not empty before upgrade");
        assertEq(vm.load(ETHERFI_REDEMPTION_MANAGER, feeSlot), bytes32(0), "ERM customStEthFeeInBps entry not empty before upgrade");

        _upgradeAll();

        EtherFiRedemptionManager erm = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER));
        assertFalse(erm.hasCustomStEthFee(random), "hasCustomStEthFee(random) true after upgrade");
        assertFalse(erm.hasCustomStEthFee(TREASURY), "hasCustomStEthFee(treasury) true after upgrade");
        assertFalse(erm.hasCustomStEthFee(ETHERFI_OPERATING_ADMIN), "hasCustomStEthFee(operating admin) true after upgrade");
        assertFalse(erm.hasCustomStEthFee(LIQUIDITY_POOL), "hasCustomStEthFee(LP) true after upgrade");
        assertEq(erm.customStEthFeeInBps(random), 0, "customStEthFeeInBps(random) non-zero after upgrade");

        // Prove the getters read mapping roots 252 and 253: write the computed entry slots directly.
        vm.store(ETHERFI_REDEMPTION_MANAGER, flagSlot, bytes32(uint256(1)));
        vm.store(ETHERFI_REDEMPTION_MANAGER, feeSlot, bytes32(uint256(7)));
        assertTrue(erm.hasCustomStEthFee(random), "hasCustomStEthFee is not rooted at slot 252");
        assertEq(erm.customStEthFeeInBps(random), 7, "customStEthFeeInBps is not rooted at slot 253");
    }

    /// @notice The PausableUntil and Pausable state sits in namespaced slots. Checks that
    ///         (a) the live getters read exactly those slots, (b) the new implementation returns the
    ///         same values, (c) the renamed `__gap_0` mapping stays at struct offset 2, where the
    ///         live `lastPauseTimestamp` reads it, and (d) EtherFiOracle, which gains PausableUntil
    ///         in #503, starts with empty PausableUntil slots.
    function test_namespacedPauseState_preserved() public {
        address[2] memory pausers = [GUARDIAN_HYPERNATIVE, EXEC_GUARDIAN_SAFE];

        // Put live, non-zero PausableUntil state on one proxy through the LIVE implementation, so
        // the new implementation has to read back a real timed pause and a real cooldown entry.
        uint256 untilBeforePause = LiquidityPool(payable(LIQUIDITY_POOL)).pausedUntil();
        vm.prank(EXEC_GUARDIAN_SAFE);
        LiquidityPool(payable(LIQUIDITY_POOL)).pauseUntil();
        assertGt(LiquidityPool(payable(LIQUIDITY_POOL)).pausedUntil(), untilBeforePause, "live LP pauseUntil had no effect");

        uint256 nonZeroLastPause;
        uint256 nU = pausableUntilProxies.length;
        uint256[] memory untilBefore = new uint256[](nU);
        uint256[] memory durationBefore = new uint256[](nU);
        bool[] memory pausedU = new bool[](nU);
        for (uint256 i = 0; i < nU; i++) {
            address p = pausableUntilProxies[i];
            untilBefore[i] = _callUint(p, abi.encodeWithSignature("pausedUntil()"));
            durationBefore[i] = _callUint(p, abi.encodeWithSignature("pauseUntilDuration()"));
            pausedU[i] = _callBool(p, abi.encodeWithSignature("paused()"));

            assertEq(uint256(vm.load(p, PAUSABLE_UNTIL_SLOT)), untilBefore[i], _l(p, "live pausedUntil not at namespaced slot+0"));
            assertEq(uint256(vm.load(p, bytes32(uint256(PAUSABLE_UNTIL_SLOT) + 1))), durationBefore[i], _l(p, "live pauseUntilDuration not at namespaced slot+1"));
            assertEq(uint256(vm.load(p, PAUSABLE_SLOT)) & 0xff == 1, pausedU[i], _l(p, "live paused not at namespaced Pausable slot"));
            for (uint256 j = 0; j < pausers.length; j++) {
                // The live implementation still exposes lastPauseTimestamp; #503 renames the
                // field to __gap_0 and drops the getter. The field must sit at struct offset 2.
                uint256 live = _callUint(p, abi.encodeWithSignature("lastPauseTimestamp(address)", pausers[j]));
                bytes32 entry = keccak256(abi.encode(pausers[j], uint256(PAUSABLE_UNTIL_SLOT) + 2));
                assertEq(uint256(vm.load(p, entry)), live, _l(p, "live lastPauseTimestamp not at namespaced slot+2"));
                if (live != 0) nonZeroLastPause++;
            }
        }

        // At least the LP entry written above, so the slot+2 check is not vacuous.
        assertGt(nonZeroLastPause, 0, "no non-zero lastPauseTimestamp entry to check");

        uint256 nP = pausableOnlyProxies.length;
        bool[] memory pausedP = new bool[](nP);
        for (uint256 i = 0; i < nP; i++) {
            address p = pausableOnlyProxies[i];
            pausedP[i] = _callBool(p, abi.encodeWithSignature("paused()"));
            assertEq(uint256(vm.load(p, PAUSABLE_SLOT)) & 0xff == 1, pausedP[i], _l(p, "live paused not at namespaced Pausable slot"));
        }

        // EtherFiOracle gains PausableUntil: its namespaced slots must be unused on the live proxy.
        assertEq(vm.load(ETHERFI_ORACLE, PAUSABLE_UNTIL_SLOT), bytes32(0), "Oracle PausableUntil slot+0 already used");
        assertEq(vm.load(ETHERFI_ORACLE, bytes32(uint256(PAUSABLE_UNTIL_SLOT) + 1)), bytes32(0), "Oracle PausableUntil slot+1 already used");

        _upgradeAll();

        for (uint256 i = 0; i < nU; i++) {
            address p = pausableUntilProxies[i];
            assertEq(_callUint(p, abi.encodeWithSignature("pausedUntil()")), untilBefore[i], _l(p, "pausedUntil changed across upgrade"));
            assertEq(_callUint(p, abi.encodeWithSignature("pauseUntilDuration()")), durationBefore[i], _l(p, "pauseUntilDuration changed across upgrade"));
            assertEq(_callBool(p, abi.encodeWithSignature("paused()")), pausedU[i], _l(p, "paused changed across upgrade"));
        }
        for (uint256 i = 0; i < nP; i++) {
            address p = pausableOnlyProxies[i];
            assertEq(_callBool(p, abi.encodeWithSignature("paused()")), pausedP[i], _l(p, "paused changed across upgrade"));
        }
        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        assertEq(oracle.pausedUntil(), 0, "Oracle pausedUntil non-zero after upgrade");
        assertEq(oracle.pauseUntilDuration(), 0, "Oracle pauseUntilDuration non-zero after upgrade");
    }

    //--------------------------------------------------------------------------------------
    //-----------------------------------  UPGRADES  ---------------------------------------
    //--------------------------------------------------------------------------------------

    /// @dev Builds every #503 implementation from the live proxies' immutables, then upgrades.
    ///      All implementations are built before any upgrade, so every constructor reads the
    ///      live wiring. The live implementations authorize upgrades through
    ///      RoleRegistry.onlyUpgradeTimelock (UPGRADE_TIMELOCK holds the role on mainnet), except
    ///      LiquidRefer, whose live implementation checks its owner. RoleRegistry itself is not in
    ///      the #503 batch (comment-only change), so it is not upgraded here.
    function _upgradeAll() internal {
        address[] memory proxies = new address[](18);
        address[] memory impls = new address[](18);

        proxies[0] = EETH; impls[0] = _newEETH();
        proxies[1] = WEETH; impls[1] = _newWeETH();
        proxies[2] = LIQUIDITY_POOL; impls[2] = _newLiquidityPool();
        proxies[3] = LIQUIFIER; impls[3] = _newLiquifier();
        proxies[4] = ETHERFI_RESTAKER; impls[4] = _newRestaker();
        proxies[5] = CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR; impls[5] = _newCmrd();
        proxies[6] = WITHDRAW_REQUEST_NFT; impls[6] = _newWithdrawRequestNft();
        proxies[7] = ETHERFI_REDEMPTION_MANAGER; impls[7] = _newRedemptionManager();
        proxies[8] = PRIORITY_WITHDRAWAL_QUEUE; impls[8] = _newPriorityQueue();
        proxies[9] = WEETH_WITHDRAW_ADAPTER; impls[9] = _newWeEthWithdrawAdapter();
        proxies[10] = AUCTION_MANAGER; impls[10] = _newAuctionManager();
        proxies[11] = ETHERFI_NODES_MANAGER; impls[11] = _newNodesManager();
        proxies[12] = ETHERFI_ORACLE; impls[12] = _newOracle();
        proxies[13] = NODE_OPERATOR_MANAGER; impls[13] = _newNodeOperatorManager();
        proxies[14] = ETHERFI_RATE_LIMITER; impls[14] = _newRateLimiter();
        proxies[15] = MEMBERSHIP_MANAGER; impls[15] = _newMembershipManager();
        proxies[16] = BLACKLISTER; impls[16] = address(new Blacklister(address(Blacklister(BLACKLISTER).roleRegistry())));
        proxies[17] = LIQUID_REFER; impls[17] = address(new LiquidRefer(ROLE_REGISTRY));

        for (uint256 i = 0; i < 17; i++) {
            vm.prank(UPGRADE_TIMELOCK);
            IUpgradeTo(proxies[i]).upgradeTo(impls[i]);
            assertEq(_implementationOf(proxies[i]), impls[i], _l(proxies[i], "implementation not switched"));
        }

        // LiquidRefer: the operating Safe (owner) executes this upgrade; the live impl checks owner.
        address lrOwner = LiquidRefer(LIQUID_REFER).owner();
        assertEq(lrOwner, ETHERFI_OPERATING_ADMIN, "LiquidRefer owner is not the operating Safe");
        vm.prank(lrOwner);
        IUpgradeTo(LIQUID_REFER).upgradeTo(impls[17]);
        assertEq(_implementationOf(LIQUID_REFER), impls[17], "LiquidRefer implementation not switched");
    }

    function _newEETH() internal returns (address) {
        EETHToken live = EETHToken(EETH);
        return address(new EETHToken(address(live.liquidityPool()), address(live.roleRegistry()), address(live.blacklister()), address(live.rateLimiter())));
    }

    function _newWeETH() internal returns (address) {
        WeETH live = WeETH(WEETH);
        return address(new WeETH(address(live.eETH()), address(live.liquidityPool()), address(live.roleRegistry()), address(live.blacklister())));
    }

    function _newLiquidityPool() internal returns (address) {
        LiquidityPool live = LiquidityPool(payable(LIQUIDITY_POOL));
        return address(new LiquidityPool(ILiquidityPool.ConstructorAddresses({
            stakingManager: address(live.stakingManager()),
            nodesManager: address(live.nodesManager()),
            eETH: address(live.eETH()),
            withdrawRequestNFT: address(live.withdrawRequestNFT()),
            liquifier: address(live.liquifier()),
            etherFiRedemptionManager: address(live.etherFiRedemptionManager()),
            roleRegistry: address(live.roleRegistry()),
            priorityWithdrawalQueue: address(live.priorityWithdrawalQueue()),
            blacklister: address(live.blacklister()),
            etherFiAdminContract: live.etherFiAdminContract()
        })));
    }

    function _newLiquifier() internal returns (address) {
        Liquifier live = Liquifier(payable(LIQUIFIER));
        return address(new Liquifier(
            ILiquifier.ConstructorAddresses({
                liquidityPool: address(live.liquidityPool()),
                lidoWithdrawalQueue: address(live.lidoWithdrawalQueue()),
                lido: address(live.lido()),
                stEth_Eth_Pool: address(live.stEth_Eth_Pool()),
                roleRegistry: address(live.roleRegistry()),
                stEthPriceFeed: address(live.stEthPriceFeed()),
                blacklister: address(live.blacklister()),
                etherfiRestaker: live.etherfiRestaker(),
                l1SyncPool: live.l1SyncPool()
            }),
            live.minDiscountRateInBps(),
            live.stalePriceWindow(),
            live.maxPriceDeviationInBps(),
            live.maxPriceThreshold()
        ));
    }

    function _newRestaker() internal returns (address) {
        EtherFiRestaker live = EtherFiRestaker(payable(ETHERFI_RESTAKER));
        return address(new EtherFiRestaker(
            address(live.liquidityPool()),
            address(live.liquifier()),
            address(live.rewardsCoordinator()),
            live.etherFiRedemptionManager(),
            address(live.roleRegistry()),
            address(live.rateLimiter()),
            address(live.eigenLayerStrategyManager()),
            address(live.eigenLayerDelegationManager())
        ));
    }

    function _newCmrd() internal returns (address) {
        return address(new CumulativeMerkleRewardsDistributor(
            address(CumulativeMerkleRewardsDistributor(payable(CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR)).roleRegistry())
        ));
    }

    function _newWithdrawRequestNft() internal returns (address) {
        WithdrawRequestNFT live = WithdrawRequestNFT(payable(WITHDRAW_REQUEST_NFT));
        return address(new WithdrawRequestNFT(address(live.liquidityPool()), address(live.roleRegistry()), address(live.blacklister()), live.etherFiAdmin()));
    }

    function _newRedemptionManager() internal returns (address) {
        EtherFiRedemptionManager live = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER));
        return address(new EtherFiRedemptionManager(
            IEtherFiRedemptionManager.ConstructorAddresses({
                liquidityPool: address(live.liquidityPool()),
                eEth: address(live.eEth()),
                weEth: address(live.weEth()),
                treasury: live.treasury(),
                roleRegistry: address(live.roleRegistry()),
                etherFiRestaker: address(live.etherFiRestaker()),
                priorityWithdrawalQueue: address(live.priorityWithdrawalQueue()),
                blacklister: address(live.blacklister()),
                stEthPriceFeed: address(live.stEthPriceFeed())
            }),
            live.maxExitFeeSplitToTreasuryInBps(),
            live.maxExitFeeInBps(),
            live.maxLowWatermarkInBpsOfTvl(),
            live.stalePriceWindow(),
            live.maxPriceThreshold()
        ));
    }

    function _newPriorityQueue() internal returns (address) {
        PriorityWithdrawalQueue live = PriorityWithdrawalQueue(payable(PRIORITY_WITHDRAWAL_QUEUE));
        return address(new PriorityWithdrawalQueue(
            address(live.liquidityPool()),
            address(live.eETH()),
            address(live.weETH()),
            address(live.blacklister()),
            address(live.roleRegistry()),
            live.minDelay()
        ));
    }

    function _newWeEthWithdrawAdapter() internal returns (address) {
        WeETHWithdrawAdapter live = WeETHWithdrawAdapter(WEETH_WITHDRAW_ADAPTER);
        return address(new WeETHWithdrawAdapter(
            address(live.weETH()),
            address(live.eETH()),
            address(live.liquidityPool()),
            address(live.roleRegistry()),
            address(live.blacklister())
        ));
    }

    function _newAuctionManager() internal returns (address) {
        AuctionManager live = AuctionManager(AUCTION_MANAGER);
        return address(new AuctionManager(
            address(live.roleRegistry()),
            address(live.blacklister()),
            address(live.nodeOperatorManager()),
            live.stakingManagerContractAddress(),
            live.treasury()
        ));
    }

    function _newNodesManager() internal returns (address) {
        EtherFiNodesManager live = EtherFiNodesManager(payable(ETHERFI_NODES_MANAGER));
        return address(new EtherFiNodesManager(address(live.stakingManager()), address(live.roleRegistry()), address(live.rateLimiter())));
    }

    function _newOracle() internal returns (address) {
        EtherFiOracle live = EtherFiOracle(ETHERFI_ORACLE);
        return address(new EtherFiOracle(live.minQuorumSize(), address(live.etherFiAdmin()), address(live.roleRegistry())));
    }

    function _newNodeOperatorManager() internal returns (address) {
        NodeOperatorManager live = NodeOperatorManager(NODE_OPERATOR_MANAGER);
        return address(new NodeOperatorManager(address(live.roleRegistry()), live.auctionManagerContractAddress()));
    }

    function _newRateLimiter() internal returns (address) {
        EtherFiRateLimiter live = EtherFiRateLimiter(ETHERFI_RATE_LIMITER);
        return address(new EtherFiRateLimiter(address(live.roleRegistry()), live.eETH(), live.weETH()));
    }

    function _newMembershipManager() internal returns (address) {
        MembershipManager live = MembershipManager(payable(MEMBERSHIP_MANAGER));
        return address(new MembershipManager(
            address(live.eETH()),
            address(live.liquidityPool()),
            address(live.membershipNFT()),
            address(live.roleRegistry()),
            address(live.blacklister())
        ));
    }

    //--------------------------------------------------------------------------------------
    //------------------------------------  PROBES  ----------------------------------------
    //--------------------------------------------------------------------------------------

    function _registerProbes() internal {
        _probesEETH();
        _probesWeETH();
        _probesLiquidityPool();
        _probesLiquifier();
        _probesRestaker();
        _probesCmrd();
        _probesWithdrawRequestNft();
        _probesRedemptionManager();
        _probesPriorityQueue();
        _probesWeEthWithdrawAdapter();
        _probesAuctionAndNodeOperators();
        _probesNodesManager();
        _probesOracle();
        _probesRateLimiter();
        _probesMembershipManager();
        _probesBlacklister();
        _probesLiquidRefer();
    }

    function _probesEETH() internal {
        address t = EETH;
        _p("EETH.totalShares", t, "totalShares()");
        _p("EETH.totalSupply", t, "totalSupply()");
        _p("EETH.name", t, "name()");
        _p("EETH.symbol", t, "symbol()");
        _p("EETH.decimals", t, "decimals()");
        _p("EETH.DOMAIN_SEPARATOR", t, "DOMAIN_SEPARATOR()");
        address[6] memory holders = [WEETH, TREASURY, PRIORITY_WITHDRAWAL_QUEUE, MEMBERSHIP_MANAGER, WITHDRAW_REQUEST_NFT, ETHERFI_REDEMPTION_MANAGER];
        for (uint256 i = 0; i < holders.length; i++) {
            _add("EETH.shares(holder)", t, abi.encodeWithSignature("shares(address)", holders[i]));
            _add("EETH.balanceOf(holder)", t, abi.encodeWithSignature("balanceOf(address)", holders[i]));
            _add("EETH.nonces(holder)", t, abi.encodeWithSignature("nonces(address)", holders[i]));
        }
        _add("EETH.allowance(WEETH_WITHDRAW_ADAPTER->LP)", t, abi.encodeWithSignature("allowance(address,address)", WEETH_WITHDRAW_ADAPTER, LIQUIDITY_POOL));
        _immutables("EETH", t, "liquidityPool()", "blacklister()", "rateLimiter()");
        _pausableUntil("EETH", t);
    }

    function _probesWeETH() internal {
        address t = WEETH;
        _p("WeETH.totalSupply", t, "totalSupply()");
        _p("WeETH.name", t, "name()");
        _p("WeETH.symbol", t, "symbol()");
        _p("WeETH.decimals", t, "decimals()");
        _p("WeETH.getRate", t, "getRate()");
        _p("WeETH.DOMAIN_SEPARATOR", t, "DOMAIN_SEPARATOR()");
        _add("WeETH.getEETHByWeETH(1e18)", t, abi.encodeWithSignature("getEETHByWeETH(uint256)", 1 ether));
        address[4] memory holders = [AAVE_AWEETH, ETHERFI_OFT_ADAPTER, WEETH_WITHDRAW_ADAPTER, PRIORITY_WITHDRAWAL_QUEUE];
        for (uint256 i = 0; i < holders.length; i++) {
            _add("WeETH.balanceOf(holder)", t, abi.encodeWithSignature("balanceOf(address)", holders[i]));
            _add("WeETH.nonces(holder)", t, abi.encodeWithSignature("nonces(address)", holders[i]));
        }
        _immutables("WeETH", t, "eETH()", "liquidityPool()", "blacklister()");
        _pausableUntil("WeETH", t);
    }

    function _probesLiquidityPool() internal {
        address t = LIQUIDITY_POOL;
        _p("LP.getTotalPooledEther", t, "getTotalPooledEther()");
        _p("LP.totalValueOutOfLp", t, "totalValueOutOfLp()");
        _p("LP.totalValueInLp", t, "totalValueInLp()");
        _p("LP.feeRecipient", t, "feeRecipient()");
        // validatorSizeWei() is removed by PR 509; UpgradeStorageIntegrity checks its old slot (225).
        _p("LP.maxWithdrawAmount", t, "maxWithdrawAmount()");
        _p("LP.minWithdrawAmount", t, "minWithdrawAmount()");
        _p("LP.escrowMigrationCompleted", t, "escrowMigrationCompleted()");
        _p("LP.amountPerShareCeil", t, "amountPerShareCeil()");
        _add("LP.amountForShare(1e18)", t, abi.encodeWithSignature("amountForShare(uint256)", 1 ether));
        _add("LP.sharesForAmount(1e18)", t, abi.encodeWithSignature("sharesForAmount(uint256)", 1 ether));
        _add("LP.getTotalEtherClaimOf(WEETH)", t, abi.encodeWithSignature("getTotalEtherClaimOf(address)", WEETH));
        _add("LP.validatorSpawner(operating admin)", t, abi.encodeWithSignature("validatorSpawner(address)", ETHERFI_OPERATING_ADMIN));
        _immutables("LP", t, "stakingManager()", "nodesManager()", "eETH()");
        _immutables("LP", t, "withdrawRequestNFT()", "liquifier()", "etherFiRedemptionManager()");
        _immutables("LP", t, "priorityWithdrawalQueue()", "blacklister()", "etherFiAdminContract()");
        _pausableUntil("LP", t);
    }

    function _probesLiquifier() internal {
        address t = LIQUIFIER;
        address[3] memory tokens = [STETH, CBETH, WBETH];
        for (uint256 i = 0; i < tokens.length; i++) {
            _add("Liquifier.tokenInfos(token)", t, abi.encodeWithSignature("tokenInfos(address)", tokens[i]));
            _add("Liquifier.isTokenWhitelisted(token)", t, abi.encodeWithSignature("isTokenWhitelisted(address)", tokens[i]));
            _add("Liquifier.getTotalPooledEther(token)", t, abi.encodeWithSignature("getTotalPooledEther(address)", tokens[i]));
        }
        _p("Liquifier.getTotalPooledEther", t, "getTotalPooledEther()");
        _p("Liquifier.timeBoundCapRefreshInterval", t, "timeBoundCapRefreshInterval()");
        _p("Liquifier.quoteStEthWithCurve", t, "quoteStEthWithCurve()");
        _immutables("Liquifier", t, "liquidityPool()", "lidoWithdrawalQueue()", "lido()");
        _immutables("Liquifier", t, "stEth_Eth_Pool()", "stEthPriceFeed()", "blacklister()");
        _immutables("Liquifier", t, "etherfiRestaker()", "l1SyncPool()", "minDiscountRateInBps()");
        _immutables("Liquifier", t, "stalePriceWindow()", "maxPriceDeviationInBps()", "maxPriceThreshold()");
        _pausableUntil("Liquifier", t);
    }

    function _probesRestaker() internal {
        address t = ETHERFI_RESTAKER;
        _p("Restaker.getTotalPooledEther", t, "getTotalPooledEther()");
        _p("Restaker.isDelegated", t, "isDelegated()");
        _p("Restaker.pendingWithdrawalRoots", t, "pendingWithdrawalRoots()");
        _add("Restaker.tokenInfos(stETH)", t, abi.encodeWithSignature("tokenInfos(address)", STETH));
        _add("Restaker.getRestakedAmount(stETH)", t, abi.encodeWithSignature("getRestakedAmount(address)", STETH));
        _add("Restaker.getTotalPooledEtherSplits(stETH)", t, abi.encodeWithSignature("getTotalPooledEtherSplits(address)", STETH));
        _add("DelegationManager.delegatedTo(Restaker)", EIGENLAYER_DELEGATION_MANAGER, abi.encodeWithSignature("delegatedTo(address)", t));
        _immutables("Restaker", t, "rewardsCoordinator()", "liquidityPool()", "liquifier()");
        _immutables("Restaker", t, "lidoWithdrawalQueue()", "lido()", "eigenLayerDelegationManager()");
        _immutables("Restaker", t, "eigenLayerStrategyManager()", "rateLimiter()", "etherFiRedemptionManager()");
        _pausableUntil("Restaker", t);
    }

    function _probesCmrd() internal {
        address t = CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR;
        _p("CMRD.claimDelay", t, "claimDelay()");
        address[3] memory tokens = [ETH_ADDRESS, ETHFI, EETH];
        for (uint256 i = 0; i < tokens.length; i++) {
            _add("CMRD.claimableMerkleRoots(token)", t, abi.encodeWithSignature("claimableMerkleRoots(address)", tokens[i]));
            _add("CMRD.pendingMerkleRoots(token)", t, abi.encodeWithSignature("pendingMerkleRoots(address)", tokens[i]));
            _add("CMRD.lastPendingMerkleUpdatedToTimestamp(token)", t, abi.encodeWithSignature("lastPendingMerkleUpdatedToTimestamp(address)", tokens[i]));
            _add("CMRD.lastRewardsCalculatedToBlock(token)", t, abi.encodeWithSignature("lastRewardsCalculatedToBlock(address)", tokens[i]));
        }
        _pausableUntil("CMRD", t);
        _add("CMRD.roleRegistry", t, abi.encodeWithSignature("roleRegistry()"));
    }

    function _probesWithdrawRequestNft() internal {
        address t = WITHDRAW_REQUEST_NFT;
        WithdrawRequestNFT wrn = WithdrawRequestNFT(payable(t));
        _p("WRN.nextRequestId", t, "nextRequestId()");
        _p("WRN.lastFinalizedRequestId", t, "lastFinalizedRequestId()");
        _p("WRN.ethAmountLockedForWithdrawal", t, "ethAmountLockedForWithdrawal()");
        _p("WRN.finalizationRatesLength", t, "finalizationRatesLength()");
        _p("WRN.name", t, "name()");
        _p("WRN.symbol", t, "symbol()");
        uint256 lastFinalized = wrn.lastFinalizedRequestId();
        uint256 newest = uint256(wrn.nextRequestId()) - 1;
        uint256[3] memory ids = [lastFinalized, lastFinalized + 1, newest];
        for (uint256 i = 0; i < ids.length; i++) {
            _add("WRN.getRequest(id)", t, abi.encodeWithSignature("getRequest(uint256)", ids[i]));
            _add("WRN.isFinalized(id)", t, abi.encodeWithSignature("isFinalized(uint256)", ids[i]));
            // isValid/ownerOf revert for a claimed (burned) request id
            _addMayRevert("WRN.isValid(id)", t, abi.encodeWithSignature("isValid(uint256)", ids[i]));
            _addMayRevert("WRN.ownerOf(id)", t, abi.encodeWithSignature("ownerOf(uint256)", ids[i]));
        }
        _immutables("WRN", t, "liquidityPool()", "blacklister()", "etherFiAdmin()");
        _pausableUntil("WRN", t);
    }

    function _probesRedemptionManager() internal {
        address t = ETHERFI_REDEMPTION_MANAGER;
        address[2] memory tokens = [ETH_ADDRESS, STETH];
        for (uint256 i = 0; i < tokens.length; i++) {
            _add("ERM.tokenToRedemptionInfo(token)", t, abi.encodeWithSignature("tokenToRedemptionInfo(address)", tokens[i]));
            _add("ERM.lowWatermarkInETH(token)", t, abi.encodeWithSignature("lowWatermarkInETH(address)", tokens[i]));
            _add("ERM.getInstantLiquidityAmount(token)", t, abi.encodeWithSignature("getInstantLiquidityAmount(address)", tokens[i]));
        }
        _add("ERM.previewRedeem(1e18, ETH)", t, abi.encodeWithSignature("previewRedeem(uint256,address)", 1 ether, ETH_ADDRESS));
        _immutables("ERM", t, "treasury()", "eEth()", "weEth()");
        _immutables("ERM", t, "liquidityPool()", "etherFiRestaker()", "lido()");
        _immutables("ERM", t, "priorityWithdrawalQueue()", "blacklister()", "stEthPriceFeed()");
        _immutables("ERM", t, "maxExitFeeSplitToTreasuryInBps()", "maxExitFeeInBps()", "maxLowWatermarkInBpsOfTvl()");
        _immutables("ERM", t, "stalePriceWindow()", "maxPriceThreshold()", "roleRegistry()");
        _pausableUntil("ERM", t);
    }

    function _probesPriorityQueue() internal {
        address t = PRIORITY_WITHDRAWAL_QUEUE;
        _p("PWQ.nonce", t, "nonce()");
        _p("PWQ.ethAmountLockedForPriorityWithdrawal", t, "ethAmountLockedForPriorityWithdrawal()");
        _p("PWQ.totalActiveRequests", t, "totalActiveRequests()");
        _p("PWQ.getRequestIds", t, "getRequestIds()");
        _p("PWQ.getFinalizedRequestIds", t, "getFinalizedRequestIds()");
        _add("PWQ.isWhitelisted(operating admin)", t, abi.encodeWithSignature("isWhitelisted(address)", ETHERFI_OPERATING_ADMIN));
        _immutables("PWQ", t, "liquidityPool()", "eETH()", "weETH()");
        _immutables("PWQ", t, "blacklister()", "minDelay()", "roleRegistry()");
        _pausableUntil("PWQ", t);
    }

    function _probesWeEthWithdrawAdapter() internal {
        address t = WEETH_WITHDRAW_ADAPTER;
        _add("WWA.getEETHByWeETH(1e18)", t, abi.encodeWithSignature("getEETHByWeETH(uint256)", 1 ether));
        _immutables("WWA", t, "weETH()", "eETH()", "liquidityPool()");
        _immutables("WWA", t, "blacklister()", "roleRegistry()", "roleRegistry()");
        _pausableUntil("WWA", t);
    }

    function _probesAuctionAndNodeOperators() internal {
        address t = AUCTION_MANAGER;
        AuctionManager am = AuctionManager(t);
        _p("AM.whitelistBidAmount", t, "whitelistBidAmount()");
        _p("AM.minBidAmount", t, "minBidAmount()");
        _p("AM.maxBidAmount", t, "maxBidAmount()");
        _p("AM.numberOfBids", t, "numberOfBids()");
        _p("AM.numberOfActiveBids", t, "numberOfActiveBids()");
        _p("AM.whitelistEnabled", t, "whitelistEnabled()");
        uint256 lastBid = am.numberOfBids() - 1;
        _add("AM.bids(lastBid)", t, abi.encodeWithSignature("bids(uint256)", lastBid));
        _add("AM.bids(1)", t, abi.encodeWithSignature("bids(uint256)", uint256(1)));
        _add("AM.getBidOwner(lastBid)", t, abi.encodeWithSignature("getBidOwner(uint256)", lastBid));
        _add("AM.isBidActive(lastBid)", t, abi.encodeWithSignature("isBidActive(uint256)", lastBid));
        _immutables("AM", t, "blacklister()", "nodeOperatorManager()", "stakingManagerContractAddress()");
        _immutables("AM", t, "treasury()", "roleRegistry()", "roleRegistry()");
        _pausableUntil("AM", t);

        address operator = am.getBidOwner(lastBid);
        address n = NODE_OPERATOR_MANAGER;
        _add("NOM.registered(operator)", n, abi.encodeWithSignature("registered(address)", operator));
        _add("NOM.addressToOperatorData(operator)", n, abi.encodeWithSignature("addressToOperatorData(address)", operator));
        _add("NOM.operatorApprovedTags(operator, EETH)", n, abi.encodeWithSignature("operatorApprovedTags(address,uint8)", operator, uint8(ILiquidityPool.SourceOfFunds.EETH)));
        _add("NOM.isEligibleToRunValidatorsForSourceOfFund(operator, EETH)", n, abi.encodeWithSignature("isEligibleToRunValidatorsForSourceOfFund(address,uint8)", operator, uint8(ILiquidityPool.SourceOfFunds.EETH)));
        _immutables("NOM", n, "auctionManagerContractAddress()", "roleRegistry()", "paused()");
    }

    function _probesNodesManager() internal {
        address t = ETHERFI_NODES_MANAGER;
        bytes32 pkHash = sha256(abi.encodePacked(PK_80194, bytes16(0)));
        _add("ENM.etherFiNodeFromPubkeyHash(PK_80194)", t, abi.encodeWithSignature("etherFiNodeFromPubkeyHash(bytes32)", pkHash));
        _add("ENM.etherfiNodeAddress(pkHash)", t, abi.encodeWithSignature("etherfiNodeAddress(uint256)", uint256(pkHash)));
        _add("ENM.etherfiNodeAddress(legacy id 28689)", t, abi.encodeWithSignature("etherfiNodeAddress(uint256)", uint256(28689)));
        address node = address(EtherFiNodesManager(payable(t)).etherFiNodeFromPubkeyHash(pkHash));
        if (node != address(0)) {
            _add("ENM.getEigenPod(node)", t, abi.encodeWithSignature("getEigenPod(address)", node));
        }
        // Forwarded-call whitelist entries: a known eigenpod selector for the eigenpod-ops holder.
        address eigenpodOps = 0xd55df81BE2Db8d2424ffE90a5E2b8Ecb0C71886a;
        _add("ENM.allowedForwardedEigenpodCalls(eigenpodOps, startCheckpoint)", t,
            abi.encodeWithSignature("allowedForwardedEigenpodCalls(address,bytes4)", eigenpodOps, bytes4(keccak256("startCheckpoint(bool)"))));
        _add("ENM.allowedForwardedExternalCalls(eigenpodOps, transfer, stETH)", t,
            abi.encodeWithSignature("allowedForwardedExternalCalls(address,bytes4,address)", eigenpodOps, bytes4(keccak256("transfer(address,uint256)")), STETH));
        _immutables("ENM", t, "stakingManager()", "rateLimiter()", "roleRegistry()");
        _pausableUntil("ENM", t);
    }

    function _probesOracle() internal {
        address t = ETHERFI_ORACLE;
        _p("Oracle.consensusVersion", t, "consensusVersion()");
        _p("Oracle.quorumSize", t, "quorumSize()");
        _p("Oracle.reportPeriodSlot", t, "reportPeriodSlot()");
        _p("Oracle.reportStartSlot", t, "reportStartSlot()");
        _p("Oracle.lastPublishedReportRefSlot", t, "lastPublishedReportRefSlot()");
        _p("Oracle.lastPublishedReportRefBlock", t, "lastPublishedReportRefBlock()");
        _p("Oracle.numCommitteeMembers", t, "numCommitteeMembers()");
        _p("Oracle.numActiveCommitteeMembers", t, "numActiveCommitteeMembers()");
        _p("Oracle.blockStampForNextReport", t, "blockStampForNextReport()");
        _p("Oracle.slotForNextReport", t, "slotForNextReport()");
        _p("Oracle.beaconGenesisTimestamp", t, "beaconGenesisTimestamp()");
        _immutables("Oracle", t, "etherFiAdmin()", "minQuorumSize()", "roleRegistry()");
        _p("Oracle.paused", t, "paused()");
    }

    function _probesRateLimiter() internal {
        address t = ETHERFI_RATE_LIMITER;
        bytes32[6] memory ids = [
            keccak256("EETH_MINT_LIMIT_ID"),
            keccak256("EETH_BURN_LIMIT_ID"),
            keccak256("STETH_REQUEST_WITHDRAWAL_LIMIT_ID"),
            keccak256("UNRESTAKING_LIMIT_ID"),
            keccak256("EXIT_REQUEST_LIMIT_ID"),
            keccak256("CONSOLIDATION_REQUEST_LIMIT_ID")
        ];
        for (uint256 i = 0; i < ids.length; i++) {
            _add("RL.limitExists(id)", t, abi.encodeWithSignature("limitExists(bytes32)", ids[i]));
            if (!EtherFiRateLimiter(t).limitExists(ids[i])) continue;
            _add("RL.getLimit(id)", t, abi.encodeWithSignature("getLimit(bytes32)", ids[i]));
            _add("RL.consumable(id)", t, abi.encodeWithSignature("consumable(bytes32)", ids[i]));
        }
        _add("RL.isConsumerAllowed(EETH_MINT, EETH)", t, abi.encodeWithSignature("isConsumerAllowed(bytes32,address)", ids[0], EETH));
        _add("RL.isConsumerAllowed(STETH_REQ, Restaker)", t, abi.encodeWithSignature("isConsumerAllowed(bytes32,address)", ids[2], ETHERFI_RESTAKER));
        _add("RL.isConsumerAllowed(EXIT_REQ, ENM)", t, abi.encodeWithSignature("isConsumerAllowed(bytes32,address)", ids[4], ETHERFI_NODES_MANAGER));
        _immutables("RL", t, "eETH()", "weETH()", "roleRegistry()");
        _p("RL.paused", t, "paused()");
    }

    function _probesMembershipManager() internal {
        address t = MEMBERSHIP_MANAGER;
        _p("MM.pointsBoostFactor", t, "pointsBoostFactor()");
        _p("MM.pointsGrowthRate", t, "pointsGrowthRate()");
        _p("MM.minDepositGwei", t, "minDepositGwei()");
        _p("MM.maxDepositTopUpPercent", t, "maxDepositTopUpPercent()");
        _p("MM.topUpCooltimePeriod", t, "topUpCooltimePeriod()");
        _p("MM.withdrawalLockBlocks", t, "withdrawalLockBlocks()");
        _p("MM.numberOfTiers", t, "numberOfTiers()");
        _p("MM.getFees", t, "getFees()");
        _p("MM.fanBoostThresholdEthAmount", t, "fanBoostThresholdEthAmount()");
        _p("MM.paused", t, "paused()");
        uint8 tiers = MembershipManager(payable(t)).numberOfTiers();
        for (uint256 i = 0; i < tiers; i++) {
            _add("MM.tierDeposits(i)", t, abi.encodeWithSignature("tierDeposits(uint256)", i));
            _add("MM.tierData(i)", t, abi.encodeWithSignature("tierData(uint256)", i));
            _add("MM.tierVaults(i)", t, abi.encodeWithSignature("tierVaults(uint256)", i));
        }
        // Per-token state for the newest and a few older membership NFTs.
        (bool ok, bytes memory ret) = MEMBERSHIP_NFT.staticcall(abi.encodeWithSignature("nextMintTokenId()"));
        require(ok, "MembershipNFT.nextMintTokenId failed");
        uint256 next = abi.decode(ret, (uint256));
        uint256[4] memory tokenIds = [next - 1, next / 2, uint256(100), uint256(1)];
        for (uint256 i = 0; i < tokenIds.length; i++) {
            _add("MM.tokenDeposits(id)", t, abi.encodeWithSignature("tokenDeposits(uint256)", tokenIds[i]));
            _add("MM.tokenData(id)", t, abi.encodeWithSignature("tokenData(uint256)", tokenIds[i]));
            _add("MM.allTimeHighDepositAmount(id)", t, abi.encodeWithSignature("allTimeHighDepositAmount(uint256)", tokenIds[i]));
            // MembershipNFT is not upgraded; valueOf reads through MembershipManager.
            _add("MembershipNFT.valueOf(id)", MEMBERSHIP_NFT, abi.encodeWithSignature("valueOf(uint256)", tokenIds[i]));
        }
        _immutables("MM", t, "eETH()", "liquidityPool()", "membershipNFT()");
        _immutables("MM", t, "blacklister()", "roleRegistry()", "roleRegistry()");
    }

    function _probesBlacklister() internal {
        address t = BLACKLISTER;
        _p("Blacklister.BLACKLIST_DURATION", t, "BLACKLIST_DURATION()");
        _p("Blacklister.roleRegistry", t, "roleRegistry()");
        address[5] memory users = [makeAddr("random-user"), ETHERFI_OPERATING_ADMIN, TREASURY, GUARDIAN_HYPERNATIVE, address(0xdead)];
        for (uint256 i = 0; i < users.length; i++) {
            _add("Blacklister.blacklistedUntil(user)", t, abi.encodeWithSignature("blacklistedUntil(address)", users[i]));
            _add("Blacklister.nonBlacklisted(user)", t, abi.encodeWithSignature("nonBlacklisted(address)", users[i]));
        }
    }

    function _probesLiquidRefer() internal {
        address t = LIQUID_REFER;
        _p("LiquidRefer.owner", t, "owner()");
        _p("LiquidRefer.paused", t, "paused()");
        address[4] memory tellers = [LIQUID_ETH_TELLER, LIQUID_USD_TELLER, LIQUID_BTC_TELLER, makeAddr("random-teller")];
        for (uint256 i = 0; i < tellers.length; i++) {
            _add("LiquidRefer.tellerWhiteList(teller)", t, abi.encodeWithSignature("tellerWhiteList(address)", tellers[i]));
        }
    }

    //--------------------------------------------------------------------------------------
    //------------------------------------  HELPERS  ---------------------------------------
    //--------------------------------------------------------------------------------------

    function _p(string memory label, address target, string memory sig) internal {
        _add(label, target, abi.encodeWithSignature(sig));
    }

    function _add(string memory label, address target, bytes memory data) internal {
        probes.push(Probe({label: label, target: target, data: data, mayRevert: false}));
    }

    /// @dev For per-id getters whose live result can be a revert (e.g. a burned token id). The
    ///      new implementation must then revert with the same data.
    function _addMayRevert(string memory label, address target, bytes memory data) internal {
        probes.push(Probe({label: label, target: target, data: data, mayRevert: true}));
    }

    function _immutables(string memory prefix, address target, string memory a, string memory b, string memory c) internal {
        _p(string.concat(prefix, ".", a), target, a);
        _p(string.concat(prefix, ".", b), target, b);
        _p(string.concat(prefix, ".", c), target, c);
    }

    function _pausableUntil(string memory prefix, address target) internal {
        _p(string.concat(prefix, ".paused"), target, "paused()");
        _p(string.concat(prefix, ".pausedUntil"), target, "pausedUntil()");
        _p(string.concat(prefix, ".pauseUntilDuration"), target, "pauseUntilDuration()");
        _p(string.concat(prefix, ".roleRegistry"), target, "roleRegistry()");
    }

    function _snapshotProbes() internal {
        uint256 reverted;
        for (uint256 i = 0; i < probes.length; i++) {
            (bool ok, bytes memory ret) = probes[i].target.staticcall(probes[i].data);
            if (!probes[i].mayRevert) {
                assertTrue(ok, string.concat("probe reverted on live impl: ", probes[i].label));
            } else if (!ok) {
                reverted++;
                emit log_named_string("probe reverts on live impl (allowed)", probes[i].label);
            }
            beforeOk.push(ok);
            before.push(ret);
        }
        emit log_named_uint("probes recorded", probes.length);
        emit log_named_uint("probes reverting on live impl (allowed)", reverted);
    }

    function _compareProbes() internal {
        for (uint256 i = 0; i < probes.length; i++) {
            (bool ok, bytes memory ret) = probes[i].target.staticcall(probes[i].data);
            assertEq(ok, beforeOk[i], string.concat("probe success changed across upgrade: ", probes[i].label));
            assertEq(ret, before[i], string.concat("state changed across upgrade: ", probes[i].label));
        }
    }

    function _implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }

    function _callUint(address target, bytes memory data) internal view returns (uint256) {
        (bool ok, bytes memory ret) = target.staticcall(data);
        require(ok && ret.length == 32, "uint getter failed");
        return abi.decode(ret, (uint256));
    }

    function _callBool(address target, bytes memory data) internal view returns (bool) {
        (bool ok, bytes memory ret) = target.staticcall(data);
        require(ok && ret.length == 32, "bool getter failed");
        return abi.decode(ret, (bool));
    }

    function _l(address proxy, string memory message) internal pure returns (string memory) {
        return string.concat(message, " @ ", vm.toString(proxy));
    }
}
