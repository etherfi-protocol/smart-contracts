// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {EtherFiPQRegistrar} from "@etherfi/staking/EtherFiPQRegistrar.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {IEigenPodManager} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";

abstract contract PQRegistrarSetup is Test {
    EtherFiNodesManager internal manager;
    EtherFiNode internal node;
    EtherFiPQRegistrar internal registrar;
    RoleRegistry internal roles;
    address internal operator = makeAddr("operator");
    address internal safe = makeAddr("operating safe");
    address internal timelock = makeAddr("operating timelock");
    address internal staking = makeAddr("staking manager");
    address internal podManager = makeAddr("eigenpod manager");

    function _setUpRegistrar(address queue, address verifier) internal {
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
        manager = new EtherFiNodesManager(staking, address(roles), address(0));
        node = new EtherFiNode(address(0), address(manager), podManager, address(0));
        vm.mockCall(
            staking,
            abi.encodeCall(IStakingManager.deployedEtherFiNodes, (address(node))),
            abi.encode(true)
        );
        _setPod(address(0));
        registrar =
            new EtherFiPQRegistrar(manager, queue, queue.codehash, verifier, verifier.codehash);
        roles.grantRole(roles.HOUSEKEEPING_OPERATIONS_ROLE(), address(registrar));
    }

    function _setPod(address pod) internal {
        vm.mockCall(
            podManager,
            abi.encodeCall(IEigenPodManager.ownerToPod, (address(node))),
            abi.encode(pod)
        );
    }

    function _pubkey(bytes memory payload) internal pure returns (bytes memory key) {
        key = new bytes(48);
        for (uint256 i; i < key.length; ++i) {
            key[i] = payload[i];
        }
    }

    function _linkAndAllow(bytes memory payload) internal returns (bytes32) {
        bytes memory key = _pubkey(payload);
        vm.prank(staking);
        manager.linkPubkeyToNode(key, address(node), 1);
        _allowPrefix(bytes4(key), true);
        return manager.calculateValidatorPubkeyHash(key);
    }

    function _allowPrefix(bytes4 prefix, bool allowed) internal {
        address queue = registrar.queue();
        vm.prank(timelock);
        manager.updateAllowedForwardedExternalCalls(address(registrar), prefix, queue, allowed);
    }

    function _approve(bytes memory payload) internal {
        bytes32 key = manager.calculateValidatorPubkeyHash(_pubkey(payload));
        vm.prank(safe);
        registrar.approve(
            key, address(node), operator, keccak256(payload), uint64(block.timestamp + 1 days)
        );
    }
}
