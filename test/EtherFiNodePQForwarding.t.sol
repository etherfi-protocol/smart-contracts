// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQNodeSetup} from "@tests/common/PQNodeSetup.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {Pausable} from "@etherfi/governance/utils/Pausable.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";

/// @dev Echo the call context without assuming an EigenLayer interface.
contract PodCallProbe {
    fallback(bytes calldata data) external payable returns (bytes memory) {
        return abi.encode(msg.sender, msg.value, data);
    }
}

contract EtherFiNodePQForwardingTest is PQNodeSetup {
    bytes4 private constant SELECTOR = bytes4(keccak256("probe(bytes)"));
    PodCallProbe private pod;
    bytes private data;

    function setUp() public {
        _setUpCurrentNode();
        pod = new PodCallProbe();
        _setPod(address(node), address(pod));
        roles.grantRole(roles.EIGENPOD_OPERATIONS_ROLE(), safe);
        data = abi.encodeWithSelector(SELECTOR, new bytes(128));
    }

    function _allowPod(bool allowed) private {
        vm.prank(timelock);
        manager.updateAllowedForwardedEigenpodCalls(safe, SELECTOR, allowed);
    }

    function _podCall(address caller, bytes memory callData) private returns (bytes[] memory) {
        address[] memory nodes = new address[](1);
        nodes[0] = address(node);
        bytes[] memory calls = new bytes[](1);
        calls[0] = callData;
        vm.prank(caller);
        return manager.forwardEigenPodCall(nodes, calls);
    }

    function test_SafeForwardsExactPodCallUntilRevoked() public {
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _podCall(safe, data);
        _allowPod(true);
        assertEq(_podCall(safe, data)[0], abi.encode(address(node), uint256(0), data));
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _podCall(relayer, data);
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _podCall(safe, hex"deadbeef");
        _allowPod(false);
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _podCall(safe, data);
    }

    function test_ExternalRouteRequiresIndependentTargetGrant() public {
        _allowPod(true);
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(safe, address(node), address(pod), data);
        _allow(safe, SELECTOR, address(pod), true);
        bytes memory registration = abi.encodeWithSelector(SELECTOR, new bytes(2394));
        bytes[] memory result = _forward(safe, address(node), address(pod), registration);
        assertEq(result[0], abi.encode(address(node), uint256(0), registration));
        address other = address(new PodCallProbe());
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(safe, address(node), other, registration);
    }

    function test_PauseAndRoleChecksStillApplyToPodCalls() public {
        _allowPod(true);
        vm.prank(safe);
        manager.pause();
        vm.expectRevert(Pausable.ContractPaused.selector);
        _podCall(safe, data);
        vm.prank(safe);
        manager.unpause();
        roles.revokeRole(roles.EIGENPOD_OPERATIONS_ROLE(), safe);
        vm.expectRevert(RoleRegistry.OnlyEigenpodOperations.selector);
        _podCall(safe, data);
    }

    function test_OnlySafeCanBatchLinkFinalKeysOnce() public {
        bytes[] memory keys = new bytes[](2);
        uint256[] memory ids = new uint256[](2);
        for (uint256 i; i < 2; ++i) {
            ids[i] = i + 1;
            bytes memory bls = abi.encodePacked(bytes32(uint256(1) << 255), bytes16(uint128(i + 1)));
            vm.prank(staking);
            manager.linkPubkeyToNode(bls, address(node), ids[i]);
            keys[i] = abi.encodePacked(bytes8(0), bytes32(i + 1), bytes8(uint64(1)));
        }
        address executor = makeAddr("executor");
        roles.grantRole(roles.EXECUTOR_OPERATIONS_ROLE(), executor);
        vm.prank(executor);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        manager.linkLegacyValidatorIds(ids, keys);
        vm.prank(relayer);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        manager.linkLegacyValidatorIds(ids, keys);
        vm.prank(safe);
        manager.linkLegacyValidatorIds(ids, keys);
        for (uint256 i; i < 2; ++i) {
            bytes32 key = manager.calculateValidatorPubkeyHash(keys[i]);
            assertEq(address(manager.etherFiNodeFromPubkeyHash(key)), address(node));
        }
        vm.prank(safe);
        vm.expectRevert(IEtherFiNodesManager.AlreadyLinked.selector);
        manager.linkLegacyValidatorIds(ids, keys);
    }
}
