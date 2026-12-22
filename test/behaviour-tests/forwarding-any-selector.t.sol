// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "@tests/behaviour-tests/prelude.t.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {IEigenPodManager} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";

/// @dev Stand-in for the EIP-8483 registration contract with a zero fee: no function selectors, only
///      a check on calldata length. Records the caller, which the consensus layer must see as the
///      validator's withdrawal address.
contract SelectorlessTarget {
    uint256 internal constant REGISTRATION_LENGTH = 2394;
    uint256 internal constant CONSOLIDATION_LENGTH = 128;

    address public lastCaller;
    bytes32 public lastCalldataHash;
    uint256 public calls;

    fallback() external payable {
        require(msg.data.length == REGISTRATION_LENGTH || msg.data.length == CONSOLIDATION_LENGTH, "length");
        lastCaller = msg.sender;
        lastCalldataHash = keccak256(msg.data);
        calls++;
    }
}

/// @notice An entry under selector 0xffffffff lets one caller send any calldata to one target. Contracts
///         without function selectors need it, since their first 4 calldata bytes change per validator.
contract ForwardingAnySelectorTest is PreludeTest {
    bytes4 internal constant ANY_SELECTOR = 0xffffffff;

    SelectorlessTarget internal target;
    address internal node;

    /// @dev PreludeTest.setUp is not virtual, so each test deploys its own target and node.
    modifier withTarget() {
        target = new SelectorlessTarget();
        vm.prank(admin);
        node = stakingManager.instantiateEtherFiNode(/*createEigenPod=*/ false);
        _;
    }

    function _request(bytes4 pubkeyPrefix, uint256 length) internal pure returns (bytes memory) {
        return bytes.concat(pubkeyPrefix, new bytes(length - 4));
    }

    function _allow(address user, bytes4 selector, address to, bool allowed) internal {
        vm.prank(admin); // OPERATION_TIMELOCK_ROLE
        etherFiNodesManager.updateAllowedForwardedExternalCalls(user, selector, to, allowed);
    }

    function _forward(address user, address to, bytes memory data) internal {
        address[] memory nodes = new address[](1);
        nodes[0] = node;
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = data;
        vm.prank(user);
        etherFiNodesManager.forwardExternalCall(nodes, payloads, to);
    }

    function test_anySelector_forwardsEveryPrefixFromTheNode() public withTarget {
        _allow(callForwarder, ANY_SELECTOR, address(target), true);

        bytes memory registration = _request(0x8a112233, 2394);
        _forward(callForwarder, address(target), registration);
        assertEq(target.lastCaller(), node);
        assertEq(target.lastCalldataHash(), keccak256(registration));

        bytes memory consolidation = _request(0xb1445566, 128);
        _forward(callForwarder, address(target), consolidation);
        assertEq(target.lastCaller(), node);
        assertEq(target.lastCalldataHash(), keccak256(consolidation));
        assertEq(target.calls(), 2);
    }

    function test_withoutAnySelector_onlyTheListedPrefixPasses() public withTarget {
        _allow(callForwarder, 0x8a112233, address(target), true);
        _forward(callForwarder, address(target), _request(0x8a112233, 2394));

        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(callForwarder, address(target), _request(0x8a112234, 2394));
        assertEq(target.calls(), 1);
    }

    function test_anySelector_doesNotReachOtherTargets() public withTarget {
        _allow(callForwarder, ANY_SELECTOR, address(target), true);
        SelectorlessTarget other = new SelectorlessTarget();

        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(callForwarder, address(other), _request(0x8a112233, 2394));
    }

    function test_anySelector_doesNotReachOtherCallers() public withTarget {
        _allow(callForwarder, ANY_SELECTOR, address(target), true);

        // holds a forwarding role, but no whitelist entry
        address other = makeAddr("otherForwarder");
        bytes32 role = roleRegistry.EIGENPOD_OPERATIONS_ROLE();
        vm.prank(roleRegistry.owner());
        roleRegistry.grantRole(role, other);

        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(other, address(target), _request(0x8a112233, 2394));
    }

    function test_anySelector_revoked() public withTarget {
        _allow(callForwarder, ANY_SELECTOR, address(target), true);
        _allow(callForwarder, ANY_SELECTOR, address(target), false);

        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        _forward(callForwarder, address(target), _request(0x8a112233, 2394));
    }

    function test_anySelector_stillCannotCreatePodOnEigenPodManager() public withTarget {
        _allow(callForwarder, ANY_SELECTOR, eigenPodManager, true);

        vm.expectRevert(IEtherFiNode.ForwardedCallNotAllowed.selector);
        _forward(callForwarder, eigenPodManager, abi.encodeWithSelector(IEigenPodManager.createPod.selector));
    }
}
