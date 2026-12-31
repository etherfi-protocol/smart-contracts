// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQDepositSetup} from "@tests/PQValidatorDeposit.t.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {ILiquidityPool} from "@etherfi/core/interfaces/ILiquidityPool.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiRateLimiter} from "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {IAuctionManager} from "@etherfi/staking/interfaces/IAuctionManager.sol";

/// @dev Upgrades the live pool, staking manager and nodes manager, then funds one validator.
///      The deposit contract is the EIP-8394 reference with a stub verifier. Bids are mocked.
contract PQValidatorDepositForkTest is PQDepositSetup {
    address internal constant UPGRADE = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address internal constant NODE = 0x393387063500AE94DA411af46feBF5c379B096D8;
    LiquidityPool internal livePool;
    StakingManager internal staker;
    RoleRegistry internal registry;
    address internal spawner = makeAddr("spawner");

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), 26_746_908);
        manager = EtherFiNodesManager(0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F);
        staker = StakingManager(payable(address(manager.stakingManager())));
        livePool = LiquidityPool(payable(staker.liquidityPool()));
        registry = RoleRegistry(address(manager.roleRegistry()));
        limiter = EtherFiRateLimiter(address(manager.rateLimiter()));
        timelock = 0xcD425f44758a08BaAB3C4908f3e3dE5776e45d7a;
        _upgradeStakingContracts();
        _upgradePool();
        _deployDepositContract();
        _setInhibited(false);

        bytes32 limit = staker.PQ_DEPOSIT_LIMIT_ID();
        vm.startPrank(timelock);
        staker.setPQDepositContract(depositContract);
        limiter.createNewLimiter(limit, 8192e9, 0);
        limiter.updateConsumers(limit, address(staker), true);
        livePool.registerValidatorSpawner(spawner);
        vm.stopPrank();

        address bids = address(staker.auctionManager());
        vm.mockCall(bids, abi.encodePacked(IAuctionManager.isBidActive.selector), abi.encode(true));
        vm.mockCall(bids, abi.encodePacked(IAuctionManager.updateSelectedBidInformation.selector), "");
    }

    function _upgradeStakingContracts() private {
        StakingManager next = new StakingManager(
            address(livePool),
            address(manager),
            address(staker.depositContractEth2()),
            address(staker.auctionManager()),
            staker.getEtherFiNodeBeacon(),
            address(registry)
        );
        EtherFiNodesManager nextManager =
            new EtherFiNodesManager(address(staker), address(registry), address(limiter));
        vm.startPrank(UPGRADE);
        staker.upgradeTo(address(next));
        manager.upgradeTo(address(nextManager));
        vm.stopPrank();
        assertEq(staker.pqQueue(), address(0));
        assertEq(staker.pqDepositContract(), address(0));
    }

    function _upgradePool() private {
        LiquidityPool next = new LiquidityPool(
            ILiquidityPool.ConstructorAddresses({
                stakingManager: address(livePool.stakingManager()),
                nodesManager: address(livePool.nodesManager()),
                eETH: address(livePool.eETH()),
                withdrawRequestNFT: address(livePool.withdrawRequestNFT()),
                liquifier: address(livePool.liquifier()),
                etherFiRedemptionManager: address(livePool.etherFiRedemptionManager()),
                roleRegistry: address(registry),
                priorityWithdrawalQueue: address(livePool.priorityWithdrawalQueue()),
                blacklister: address(livePool.blacklister()),
                etherFiAdminContract: livePool.etherFiAdminContract(),
                membershipManager: livePool.membershipManager()
            })
        );
        assertLe(address(next).code.length, 24576);
        vm.prank(UPGRADE);
        livePool.upgradeTo(address(next));
    }

    function test_forkFullDepositKeepsTotalPooledEther() public {
        uint256 amount = 32 ether;
        IStakingManager.PQDepositData[] memory deposits = _one(_deposit(7, amount));
        uint256[] memory ids = _ids(type(uint64).max - 1, 1);

        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        livePool.batchRegisterPQ(deposits, ids, NODE);
        vm.prank(spawner);
        livePool.batchRegisterPQ(deposits, ids, NODE);

        vm.expectRevert(RoleRegistry.OnlyOracleOperations.selector);
        livePool.batchCreatePQValidators(deposits, ids, NODE);

        address oracle = registry.roleHolders(registry.ORACLE_OPERATIONS_ROLE())[0];
        uint256 pooled = livePool.getTotalPooledEther();
        uint256 inside = livePool.totalValueInLp();
        uint256 outside = livePool.totalValueOutOfLp();
        vm.prank(oracle);
        livePool.batchCreatePQValidators(deposits, ids, NODE);

        assertEq(livePool.getTotalPooledEther(), pooled);
        assertEq(livePool.totalValueInLp(), inside - amount);
        assertEq(livePool.totalValueOutOfLp(), outside + amount);
        assertEq(depositContract.balance, amount);
        bytes32 hash = manager.calculateValidatorPubkeyHash(
            abi.encodePacked(bytes8(0), deposits[0].xmssPubkey)
        );
        assertEq(address(manager.etherFiNodeFromPubkeyHash(hash)), NODE);
    }

    function test_forkCannotFundMoreThanThePoolHolds() public {
        uint256 held = livePool.totalValueInLp();
        assertLt(held, 8192 ether * 40);
        uint256 count = held / 8192 ether + 1;
        IStakingManager.PQDepositData[] memory deposits =
            new IStakingManager.PQDepositData[](count);
        for (uint256 i; i < count; ++i) {
            deposits[i] = _deposit(i + 1, 8192 ether);
        }
        uint256[] memory ids = _ids(type(uint64).max - 100, count);
        address oracle = registry.roleHolders(registry.ORACLE_OPERATIONS_ROLE())[0];
        vm.prank(oracle);
        vm.expectRevert(LiquidityPool.InsufficientLiquidity.selector);
        livePool.batchCreatePQValidators(deposits, ids, NODE);
    }
}
