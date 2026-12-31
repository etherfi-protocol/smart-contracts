// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EtherFiNodePQInteropTest} from "@tests/EtherFiNodePQInterop.t.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {IEigenPod, IEigenPodTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";

/// @dev Replays the public test vector through the deployed manager and two beacon proxies.
///      Only the fork receives the draft runtimes, synthetic validator link and relay permission.
contract EtherFiNodePQForkTest is EtherFiNodePQInteropTest {
    address internal constant UPGRADE = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address internal constant POD_NODE = 0x74B87A389f7fcC468A472370Dc151264D8b32796;

    function setUp() public override {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), 26_746_908);
        manager = EtherFiNodesManager(0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F);
        node = EtherFiNode(payable(0x393387063500AE94DA411af46feBF5c379B096D8));
        safe = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
        timelock = 0xcD425f44758a08BaAB3C4908f3e3dE5776e45d7a;
        relayer = 0x67E10B7764A99165665557B3E6cF24555bfC88c3;
        staking = address(manager.stakingManager());
        _loadFixture();
        _upgradeStakingManager();
        _upgradeManager();
        _upgradeBeacon();
        _setQueue(QUEUE);

        bytes memory pubkey = _pubkey(payload);
        key = manager.calculateValidatorPubkeyHash(pubkey);
        vm.prank(staking);
        manager.linkPubkeyToNode(pubkey, address(node), type(uint64).max - 1);
        _allowRelay(relayer, true);
    }

    function _upgradeStakingManager() private {
        StakingManager live = StakingManager(payable(staking));
        StakingManager next = new StakingManager(
            live.liquidityPool(),
            address(manager),
            address(live.depositContractEth2()),
            address(live.auctionManager()),
            live.getEtherFiNodeBeacon(),
            address(live.roleRegistry())
        );
        vm.prank(UPGRADE);
        live.upgradeTo(address(next));
        assertEq(live.pqQueue(), address(0));
    }

    function _upgradeManager() private {
        address registry = address(manager.roleRegistry());
        address bucket = address(manager.rateLimiter());
        EtherFiNodesManager next = new EtherFiNodesManager(staking, registry, bucket);
        assertLe(address(next).code.length, 24576);
        vm.prank(UPGRADE);
        manager.upgradeTo(address(next));
        assertEq(address(manager.stakingManager()), staking);
        assertEq(address(manager.roleRegistry()), registry);
        assertEq(address(manager.rateLimiter()), bucket);
    }

    function _upgradeBeacon() private {
        StakingManager staker = StakingManager(payable(staking));
        address pool = address(node.liquidityPool());
        address pods = address(node.eigenPodManager());
        address delegation = address(node.delegationManager());
        address pod = address(EtherFiNode(payable(POD_NODE)).getEigenPod());
        assertNotEq(pod, address(0));
        assertEq(address(node.getEigenPod()), address(0));
        EtherFiNode next = new EtherFiNode(
            pool,
            address(manager),
            pods,
            delegation,
            address(manager.roleRegistry()),
            address(manager.rateLimiter())
        );
        assertNotEq(staker.implementation(), address(next));
        vm.prank(UPGRADE);
        staker.upgradeEtherFiNode(address(next));
        assertEq(staker.implementation(), address(next));
        assertEq(address(EtherFiNode(payable(POD_NODE)).getEigenPod()), pod);
        assertEq(address(node.getEigenPod()), address(0));
    }

    function test_forkPQConsolidationRecordsNodeAndConsumesCapacity() public {
        _approve(payload);
        _register(payload);
        _dequeue();
        bytes memory source = abi.encodePacked(bytes32(uint256(1) << 255), bytes16(uint128(7)));
        vm.prank(staking);
        manager.linkPubkeyToNode(source, address(node), type(uint64).max - 2);
        _allow(relayer, EtherFiNode.requestPQConsolidation.selector, address(node), true);
        bytes32 bucket = manager.CONSOLIDATION_REQUEST_LIMIT_ID();
        vm.startPrank(timelock);
        manager.rateLimiter().updateConsumers(bucket, address(node), true);
        manager.rateLimiter().setRemaining(bucket, 8192e9);
        vm.stopPrank();
        bytes memory data = abi.encodePacked(source, bytes32(0), _pubkey(payload));
        _approve(data);
        _forward(
            relayer,
            address(node),
            address(node),
            abi.encodeCall(EtherFiNode.requestPQConsolidation, (data))
        );
        assertEq(_dequeue(), abi.encodePacked(address(node), data, bytes2(0)));
        assertEq(manager.rateLimiter().consumable(bucket), 0);
    }

    function test_forkPartialWithdrawalWithXMSSAlias() public {
        _approve(payload);
        _register(payload);
        bytes memory record = _dequeue();
        bytes memory xmss = new bytes(48);
        // The execution record starts with the node address, then the BLS public key.
        for (uint256 i; i < 40; ++i) {
            xmss[8 + i] = record[68 + i];
        }
        uint256[] memory ids = new uint256[](1);
        ids[0] = type(uint64).max - 1;
        bytes[] memory keys = new bytes[](1);
        keys[0] = xmss;
        vm.prank(safe);
        manager.linkLegacyValidatorIds(ids, keys);

        RoleRegistry registry = RoleRegistry(address(manager.roleRegistry()));
        address executor = registry.roleHolders(registry.EXECUTOR_OPERATIONS_ROLE())[0];
        uint256 fee = node.getWithdrawalRequestFee();
        address endpoint = node.WITHDRAWAL_REQUEST_PREDEPLOY();
        uint256 before = endpoint.balance;
        IEigenPodTypes.WithdrawalRequest[] memory reqs = new IEigenPodTypes.WithdrawalRequest[](1);
        reqs[0] = IEigenPodTypes.WithdrawalRequest(xmss, 1e9);
        vm.deal(executor, fee);
        vm.expectCall(endpoint, fee, abi.encodePacked(xmss, uint64(1e9)));
        vm.prank(executor);
        manager.requestExecutionLayerTriggeredWithdrawal{value: fee}(reqs);
        assertEq(endpoint.balance, before + fee);
    }

    /// @dev Exercise a real, read-only pod selector until the EigenLayer PQ ABI is published.
    function test_forkSafeForwardsOnlyThroughGrantedPodRoutes() public {
        RoleRegistry registry = RoleRegistry(address(manager.roleRegistry()));
        assertTrue(registry.hasRole(registry.OPERATION_MULTISIG_ROLE(), safe));
        assertTrue(
            registry.hasRole(registry.HOUSEKEEPING_OPERATIONS_ROLE(), safe)
                || registry.hasRole(registry.EIGENPOD_OPERATIONS_ROLE(), safe),
            "operating Safe cannot forward"
        );
        address[] memory nodes = new address[](1);
        nodes[0] = POD_NODE;
        StakingManager staker = StakingManager(payable(staking));
        if (!staker.deployedEtherFiNodes(POD_NODE)) {
            vm.prank(safe);
            staker.backfillExistingEtherFiNodes(nodes);
        }
        IEigenPod pod = EtherFiNode(payable(POD_NODE)).getEigenPod();
        bytes4 selector = IEigenPod.activeValidatorCount.selector;
        bytes[] memory data = new bytes[](1);
        data[0] = abi.encodeWithSelector(selector);
        uint256 expected = pod.activeValidatorCount();

        vm.prank(timelock);
        manager.updateAllowedForwardedEigenpodCalls(safe, selector, true);
        vm.prank(safe);
        bytes[] memory result = manager.forwardEigenPodCall(nodes, data);
        assertEq(abi.decode(result[0], (uint256)), expected);
        vm.prank(timelock);
        manager.updateAllowedForwardedEigenpodCalls(safe, selector, false);

        _allow(safe, selector, address(pod), true);
        result = _forward(safe, POD_NODE, address(pod), data[0]);
        assertEq(abi.decode(result[0], (uint256)), expected);
        _allow(safe, selector, address(pod), false);
    }
}
