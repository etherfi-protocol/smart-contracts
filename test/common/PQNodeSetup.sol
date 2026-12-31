// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EtherFiRateLimiter} from "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import {Test} from "forge-std/Test.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {IEigenPodManager} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";

/// @dev Beacon-proxied nodes behind the manager and shared rate limiter.
abstract contract PQNodeSetup is Test {
    EtherFiNodesManager internal manager;
    EtherFiNode internal node;
    RoleRegistry internal roles;
    EtherFiRateLimiter internal limiter;
    UpgradeableBeacon internal beacon;
    address internal relayer = makeAddr("housekeeping relayer");
    address internal safe = makeAddr("operating safe");
    address internal timelock = makeAddr("operating timelock");
    address internal staking;
    address internal pool = makeAddr("liquidity pool");
    address internal auction = makeAddr("auction manager");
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
        limiter = new EtherFiRateLimiter(address(roles), address(0), address(0));
        // The manager and the staking manager refer to each other. Three contracts come first.
        staking = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        manager = new EtherFiNodesManager(staking, address(roles), address(limiter));
        beacon = new UpgradeableBeacon(address(_currentImplementation()));
        StakingManager deployed = new StakingManager(
            pool, address(manager), address(0), auction, address(beacon), address(roles)
        );
        assertEq(address(deployed), staking);
        node = _newNode();
    }

    function _setQueue(address queue) internal {
        vm.prank(timelock);
        StakingManager(payable(staking)).setPQQueue(queue);
    }

    function _currentImplementation() internal returns (EtherFiNode) {
        return new EtherFiNode(
            address(0), address(manager), podManager, address(0), address(roles), address(limiter)
        );
    }

    function _newNode() internal returns (EtherFiNode created) {
        created = EtherFiNode(payable(address(new BeaconProxy(address(beacon), ""))));
        address[] memory nodes = new address[](1);
        nodes[0] = address(created);
        vm.prank(safe);
        StakingManager(payable(staking)).backfillExistingEtherFiNodes(nodes);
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

    /// @dev The 48-byte form Izar requests use: eight zero bytes, then the XMSS public key.
    function _xmssKey(bytes memory payload) internal pure returns (bytes memory key) {
        key = new bytes(48);
        for (uint256 i; i < 40; ++i) {
            key[i + 8] = payload[i + 48];
        }
    }

    function _nodeOf(bytes memory pubkey) internal view returns (address) {
        return address(
            manager.etherFiNodeFromPubkeyHash(manager.calculateValidatorPubkeyHash(pubkey))
        );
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
        _allow(caller, EtherFiNode.registerPQ.selector, address(node), allowed);
    }

    function _approve(bytes memory payload) internal {
        bytes32 key = manager.calculateValidatorPubkeyHash(_pubkey(payload));
        vm.prank(safe);
        node.approvePQ(key, keccak256(payload), uint64(block.timestamp + 1 days));
    }

    function _register(bytes memory payload) internal returns (bytes[] memory) {
        return _forward(
            relayer, address(node), address(node), abi.encodeCall(EtherFiNode.registerPQ, (payload))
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
