// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodePQ} from "@etherfi/staking/EtherFiNodePQ.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {IEigenPodManager} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";

/// @dev Beacon-proxied nodes behind the unmodified manager, starting on the current implementation.
abstract contract PQNodeSetup is Test {
    EtherFiNodesManager internal manager;
    EtherFiNodePQ internal node;
    RoleRegistry internal roles;
    UpgradeableBeacon internal beacon;
    address internal relayer = makeAddr("housekeeping relayer");
    address internal safe = makeAddr("operating safe");
    address internal timelock = makeAddr("operating timelock");
    address internal staking = makeAddr("staking manager");
    address internal podManager = makeAddr("eigenpod manager");

    function _setUpCurrentNode() internal {
        roles = RoleRegistry(
            address(
                new ERC1967Proxy(
                    address(new RoleRegistry(address(this))),
                    abi.encodeCall(RoleRegistry.initialize, (address(this)))
                )
            )
        );
        roles.grantRole(roles.OPERATION_MULTISIG_ROLE(), safe);
        roles.grantRole(roles.OPERATION_TIMELOCK_ROLE(), timelock);
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), relayer);
        manager = new EtherFiNodesManager(staking, address(roles), address(0));
        beacon = new UpgradeableBeacon(address(_currentImplementation()));
        node = _newNode();
    }

    function _currentImplementation() internal returns (EtherFiNode) {
        return new EtherFiNode(address(0), address(manager), podManager, address(0));
    }

    function _pqImplementation(EtherFiNodePQ.PQConfig memory config)
        internal
        returns (EtherFiNodePQ)
    {
        return new EtherFiNodePQ(address(0), address(manager), podManager, address(0), config);
    }

    function _upgradeToPQ(address queue, address verifier) internal {
        beacon.upgradeTo(address(_pqImplementation(_config(queue, verifier))));
    }

    function _config(address queue, address verifier)
        internal
        view
        returns (EtherFiNodePQ.PQConfig memory)
    {
        return EtherFiNodePQ.PQConfig(queue, queue.codehash, verifier, verifier.codehash);
    }

    function _newNode() internal returns (EtherFiNodePQ created) {
        created = EtherFiNodePQ(payable(address(new BeaconProxy(address(beacon), ""))));
        vm.mockCall(
            staking,
            abi.encodeCall(IStakingManager.deployedEtherFiNodes, (address(created))),
            abi.encode(true)
        );
        _setPod(address(created), address(0));
    }

    function _setPod(address owner, address pod) internal {
        vm.mockCall(
            podManager, abi.encodeCall(IEigenPodManager.ownerToPod, (owner)), abi.encode(pod)
        );
    }

    function _pubkey(bytes memory payload) internal pure returns (bytes memory key) {
        key = new bytes(48);
        for (uint256 i; i < key.length; ++i) {
            key[i] = payload[i];
        }
    }

    function _link(bytes memory payload) internal returns (bytes32) {
        bytes memory key = _pubkey(payload);
        vm.prank(staking);
        manager.linkPubkeyToNode(key, address(node), 1);
        return manager.calculateValidatorPubkeyHash(key);
    }

    function _allow(address caller, bytes4 selector, address target, bool allowed) internal {
        vm.prank(timelock);
        manager.updateAllowedForwardedExternalCalls(caller, selector, target, allowed);
    }

    function _allowRelay(address caller, bool allowed) internal {
        _allow(caller, EtherFiNodePQ.registerPQ.selector, address(node), allowed);
    }

    function _approve(bytes memory payload) internal {
        bytes32 key = manager.calculateValidatorPubkeyHash(_pubkey(payload));
        vm.prank(safe);
        node.approvePQ(key, keccak256(payload), uint64(block.timestamp + 1 days));
    }

    function _register(bytes memory payload) internal returns (bytes[] memory) {
        return _forward(
            relayer,
            address(node),
            address(node),
            abi.encodeCall(EtherFiNodePQ.registerPQ, (payload))
        );
    }

    /// @dev Makes no external call before the forward, so callers can set `vm.expectRevert` first.
    function _forward(address caller, address from, address target, bytes memory data)
        internal
        returns (bytes[] memory)
    {
        address[] memory nodes = new address[](1);
        nodes[0] = from;
        bytes[] memory calls = new bytes[](1);
        calls[0] = data;
        vm.prank(caller);
        return manager.forwardExternalCall(nodes, calls, target);
    }
}
