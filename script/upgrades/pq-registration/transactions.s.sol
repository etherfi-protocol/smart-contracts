// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Script.sol";
import {
    UUPSUpgradeable
} from "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EtherFiTimelock} from "@etherfi/governance/EtherFiTimelock.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiRateLimiter} from "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import {IEigenPodTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";
import {DeployPQRegistration} from "./deploy.s.sol";

/**
 * @title PQRegistrationTransactions
 * @notice Governance transactions for the XMSS registration release (PR #525), in this order:
 *
 *   1. OPERATING_TIMELOCK, full-exit limit. Creates FULL_EXIT_REQUEST_LIMIT_ID and lets
 *      EtherFiNodesManager consume it. It must execute before batch 2: without it, every full
 *      exit reverts once the manager is upgraded.
 *   2. UPGRADE_TIMELOCK, StakingManager, then EtherFiNodesManager, then the EtherFiNode beacon.
 *   3. OPERATING_TIMELOCK, registerPQ permissions. Lets the housekeeping account forward
 *      registerPQ to each node in nodes.json and skips nodes already allowed. It must execute
 *      after batch 2: older nodes accept the call and do nothing. For nodes added later, run
 *      it alone with --sig "allowNodes()".
 *
 * run() rehearses all three on a fork and prints the calldata. It never broadcasts.
 *
 * Not included: setPQQueue, which waits for Ethereum to deploy the queue, and the capacity of
 * CONSOLIDATION_REQUEST_LIMIT_ID, which allows a quarter of today's moves after batch 2.
 *
 * command:
 * forge script script/upgrades/pq-registration/transactions.s.sol:PQRegistrationTransactions \
 *   --fork-url $MAINNET_RPC_URL -vv
 */
contract PQRegistrationTransactions is DeployPQRegistration {
    /// @dev Holder of HOUSEKEEPING_OPERATIONS_ROLE that relays Safe-approved payloads.
    address constant HOUSEKEEPING = 0x67E10B7764A99165665557B3E6cF24555bfC88c3;
    string constant NODES_FILE = "script/upgrades/pq-registration/nodes.json";

    /// @dev 30 full exits a day at 8,192 ETH each. Today's shared limit also allows 30 a day, at
    ///      2,048 ETH each.
    uint64 constant FULL_EXIT_CAPACITY_GWEI = 30 * 8192 * 1e9;
    uint64 constant FULL_EXIT_REFILL_GWEI_PER_SECOND = FULL_EXIT_CAPACITY_GWEI / 1 days;

    bytes32 constant LIMIT_SALT = keccak256("etherfi.pq-registration.pr525.limit");
    bytes32 constant UPGRADE_SALT = keccak256("etherfi.pq-registration.pr525.upgrade");

    EtherFiNodesManager constant manager = EtherFiNodesManager(ETHERFI_NODES_MANAGER);
    StakingManager constant stakingManager = StakingManager(STAKING_MANAGER);
    EtherFiRateLimiter constant limiter = EtherFiRateLimiter(ETHERFI_RATE_LIMITER);

    struct Batch {
        string name;
        address payable timelock;
        address safe;
        bytes32 salt;
        address[] targets;
        bytes[] data;
    }

    function run() public override {
        _deployAll();
        bytes32 limitId = EtherFiNodesManager(etherFiNodesManagerImpl).FULL_EXIT_REQUEST_LIMIT_ID();
        ImmutableSnapshot memory managerBefore =
            takeImmutableSnapshot(ETHERFI_NODES_MANAGER, _managerImmutables());
        ImmutableSnapshot memory stakingBefore =
            takeImmutableSnapshot(STAKING_MANAGER, _stakingManagerImmutables());

        _rehearse(_limitBatch(limitId));
        require(limiter.isConsumerAllowed(limitId, ETHERFI_NODES_MANAGER), "limit not ready");

        _rehearse(_upgradeBatch());
        _verifyUpgrade(managerBefore, stakingBefore);

        allowNodes();
        _verifyFullExit(limitId);
    }

    /// @notice Batch 3 alone, for nodes added to nodes.json after the upgrade is live.
    function allowNodes() public {
        address[] memory nodes = _nodesToAllow();
        if (nodes.length != 0) _rehearse(_permissionBatch(nodes));
        _verifyPermissions();
    }

    //---------------------------------------------------------------------------
    //-----------------------------  Batches  -----------------------------------
    //---------------------------------------------------------------------------

    function _limitBatch(bytes32 limitId) internal view returns (Batch memory batch) {
        require(!limiter.limitExists(limitId), "full-exit limit already exists");
        batch = _operatingBatch("1. full-exit limit", LIMIT_SALT, 2);
        batch.targets[0] = ETHERFI_RATE_LIMITER;
        batch.data[0] = abi.encodeCall(
            EtherFiRateLimiter.createNewLimiter,
            (limitId, FULL_EXIT_CAPACITY_GWEI, FULL_EXIT_REFILL_GWEI_PER_SECOND)
        );
        batch.targets[1] = ETHERFI_RATE_LIMITER;
        batch.data[1] = abi.encodeCall(
            EtherFiRateLimiter.updateConsumers, (limitId, ETHERFI_NODES_MANAGER, true)
        );
    }

    function _upgradeBatch() internal view returns (Batch memory batch) {
        batch = Batch({
            name: "2. upgrades",
            timelock: payable(UPGRADE_TIMELOCK),
            safe: ETHERFI_UPGRADE_ADMIN,
            salt: UPGRADE_SALT,
            targets: new address[](3),
            data: new bytes[](3)
        });
        batch.targets[0] = STAKING_MANAGER;
        batch.data[0] = abi.encodeCall(UUPSUpgradeable.upgradeTo, (stakingManagerImpl));
        batch.targets[1] = ETHERFI_NODES_MANAGER;
        batch.data[1] = abi.encodeCall(UUPSUpgradeable.upgradeTo, (etherFiNodesManagerImpl));
        // Last, because the new node calls the new StakingManager.
        batch.targets[2] = STAKING_MANAGER;
        batch.data[2] = abi.encodeCall(StakingManager.upgradeEtherFiNode, (etherFiNodeImpl));
    }

    function _permissionBatch(address[] memory nodes) internal pure returns (Batch memory batch) {
        // The salt covers the node list, so a later batch for new nodes gets its own id.
        bytes32 salt = keccak256(abi.encode("etherfi.pq-registration.pr525.permissions", nodes));
        batch = _operatingBatch("3. registerPQ permissions", salt, nodes.length);
        for (uint256 i; i < nodes.length; ++i) {
            batch.targets[i] = ETHERFI_NODES_MANAGER;
            batch.data[i] = abi.encodeCall(
                EtherFiNodesManager.updateAllowedForwardedExternalCalls,
                (HOUSEKEEPING, IEtherFiNode.registerPQ.selector, nodes[i], true)
            );
        }
    }

    function _operatingBatch(string memory name, bytes32 salt, uint256 calls)
        private
        pure
        returns (Batch memory)
    {
        return Batch({
            name: name,
            timelock: payable(OPERATING_TIMELOCK),
            safe: ETHERFI_OPERATING_ADMIN,
            salt: salt,
            targets: new address[](calls),
            data: new bytes[](calls)
        });
    }

    function _listedNodes() internal view returns (address[] memory) {
        return vm.parseJsonAddressArray(vm.readFile(NODES_FILE), ".nodes");
    }

    /// @dev Listed nodes that still need the permission. Reverts on one that cannot use registerPQ.
    function _nodesToAllow() internal view returns (address[] memory nodes) {
        address[] memory listed = _listedNodes();
        nodes = new address[](listed.length);
        uint256 count;
        for (uint256 i; i < listed.length; ++i) {
            require(stakingManager.deployedEtherFiNodes(listed[i]), "not an EtherFiNode");
            require(address(IEtherFiNode(listed[i]).getEigenPod()) == address(0), "node has a pod");
            if (!_isAllowed(listed[i])) nodes[count++] = listed[i];
        }
        assembly {
            mstore(nodes, count)
        }
    }

    function _isAllowed(address node) internal view returns (bool) {
        return manager.allowedForwardedExternalCalls(
            HOUSEKEEPING, IEtherFiNode.registerPQ.selector, node
        );
    }

    //---------------------------------------------------------------------------
    //-----------------------------  Rehearsal  ---------------------------------
    //---------------------------------------------------------------------------

    /// @dev Prints the Safe calldata, then schedules and executes the batch from the real Safe.
    function _rehearse(Batch memory batch) internal {
        EtherFiTimelock timelock = EtherFiTimelock(batch.timelock);
        uint256 delay = timelock.getMinDelay();
        uint256[] memory values = new uint256[](batch.targets.length);
        bytes memory schedule = abi.encodeCall(
            timelock.scheduleBatch, (batch.targets, values, batch.data, 0, batch.salt, delay)
        );
        bytes memory execute = abi.encodeCall(
            timelock.executeBatch, (batch.targets, values, batch.data, 0, batch.salt)
        );
        console2.log("===", batch.name);
        console2.log("timelock:", batch.timelock);
        console2.log("safe:", batch.safe);
        console2.log("delay in seconds:", delay);
        for (uint256 i; i < batch.targets.length; ++i) {
            console2.log("call target:", batch.targets[i]);
            console2.logBytes(batch.data[i]);
        }
        console2.log("schedule calldata:");
        console2.logBytes(schedule);
        console2.log("execute calldata:");
        console2.logBytes(execute);

        _callAs(batch.safe, batch.timelock, schedule);
        vm.warp(block.timestamp + delay);
        _callAs(batch.safe, batch.timelock, execute);
        console2.log("[OK] executed on fork");
    }

    function _callAs(address sender, address target, bytes memory data) private {
        vm.prank(sender);
        (bool success, bytes memory result) = target.call(data);
        if (!success) {
            assembly {
                revert(add(result, 0x20), mload(result))
            }
        }
    }

    function _verifyUpgrade(
        ImmutableSnapshot memory managerBefore,
        ImmutableSnapshot memory stakingBefore
    ) internal view {
        require(getImplementation(STAKING_MANAGER) == stakingManagerImpl, "StakingManager impl");
        require(
            getImplementation(ETHERFI_NODES_MANAGER) == etherFiNodesManagerImpl, "manager impl"
        );
        require(stakingManager.implementation() == etherFiNodeImpl, "node impl");
        require(stakingManager.pqQueue() == address(0), "queue set early");
        verifyImmutablesUnchanged(
            managerBefore,
            takeImmutableSnapshot(ETHERFI_NODES_MANAGER, _managerImmutables()),
            "EtherFiNodesManager"
        );
        verifyImmutablesUnchanged(
            stakingBefore,
            takeImmutableSnapshot(STAKING_MANAGER, _stakingManagerImmutables()),
            "StakingManager"
        );
        verifyNotReinitializable(ETHERFI_NODES_MANAGER, "EtherFiNodesManager");
        verifyNotReinitializable(STAKING_MANAGER, "StakingManager");
    }

    function _verifyPermissions() internal view {
        RoleRegistry roles = RoleRegistry(ROLE_REGISTRY);
        require(
            roles.hasRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), HOUSEKEEPING), "relayer has no role"
        );
        address[] memory listed = _listedNodes();
        for (uint256 i; i < listed.length; ++i) {
            require(_isAllowed(listed[i]), "node not allowed");
            // The new node rejects outside callers. An older one accepts any call and returns.
            (bool success, bytes memory result) =
                listed[i].staticcall(abi.encodeCall(IEtherFiNode.registerPQ, ("")));
            require(
                !success && bytes4(result) == IEtherFiNode.InvalidCaller.selector, "old node code"
            );
        }
        console2.log("[OK] registerPQ allowed on nodes:", listed.length);
    }

    /// @dev A full exit from a listed node uses the new limit and leaves the partial limit alone.
    function _verifyFullExit(bytes32 limitId) internal {
        address node = _listedNodes()[0];
        IEigenPodTypes.WithdrawalRequest[] memory requests =
            new IEigenPodTypes.WithdrawalRequest[](1);
        requests[0].pubkey = abi.encodePacked(keccak256("rehearsal key"), bytes16(uint128(1)));
        vm.prank(STAKING_MANAGER);
        manager.linkPubkeyToNode(requests[0].pubkey, node, type(uint64).max);

        RoleRegistry roles = RoleRegistry(ROLE_REGISTRY);
        address executor = roles.roleHolders(roles.EXECUTOR_OPERATIONS_ROLE())[0];
        uint256 fee = IEtherFiNode(node).getWithdrawalRequestFee();
        uint64 partialBefore = limiter.consumable(manager.EXIT_REQUEST_LIMIT_ID());
        require(limiter.consumable(limitId) == FULL_EXIT_CAPACITY_GWEI, "limit not full");

        vm.deal(executor, fee);
        vm.prank(executor);
        manager.requestExecutionLayerTriggeredWithdrawal{value: fee}(requests);

        require(
            limiter.consumable(limitId) == FULL_EXIT_CAPACITY_GWEI - 8192 * 1e9, "wrong charge"
        );
        require(
            limiter.consumable(manager.EXIT_REQUEST_LIMIT_ID()) == partialBefore, "partial charged"
        );
        console2.log("[OK] full exit used 8,192 ETH of the new limit");
    }

    function _managerImmutables() private pure returns (bytes4[] memory s) {
        s = new bytes4[](3);
        s[0] = bytes4(keccak256("stakingManager()"));
        s[1] = bytes4(keccak256("roleRegistry()"));
        s[2] = bytes4(keccak256("rateLimiter()"));
    }

    function _stakingManagerImmutables() private pure returns (bytes4[] memory s) {
        s = new bytes4[](6);
        s[0] = bytes4(keccak256("liquidityPool()"));
        s[1] = bytes4(keccak256("etherFiNodesManager()"));
        s[2] = bytes4(keccak256("depositContractEth2()"));
        s[3] = bytes4(keccak256("auctionManager()"));
        s[4] = bytes4(keccak256("etherFiNodeBeacon()"));
        s[5] = bytes4(keccak256("roleRegistry()"));
    }
}
