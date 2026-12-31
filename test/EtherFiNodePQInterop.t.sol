// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQNodeSetup} from "@tests/common/PQNodeSetup.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {IEtherFiNode} from "@etherfi/staking/interfaces/IEtherFiNode.sol";

/// @dev The fixture pins Ethereum execution-specs bytecode and its first chain 1 validator proof.
abstract contract PQInteropSetup is PQNodeSetup {
    address internal constant QUEUE = 0x8b60B223EedAaffD3d87794C0233a8cB540a8483;
    address internal constant VERIFIER = 0xF6CC809047689a1aDf3cee4F53D6F1aA980c8483;
    address internal constant SYSTEM = 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE;

    bytes internal payload;
    bytes internal registration;
    bytes32 internal key;

    function setUp() public virtual {
        vm.chainId(1);
        _loadFixture();
        _setUpCurrentNode();
        _setQueue(QUEUE);
        key = _link(payload);
        _allowRelay(relayer, true);
    }

    function _loadFixture() internal {
        string memory fixture = vm.readFile("test/common/eip8483.json");
        vm.etch(QUEUE, vm.parseJsonBytes(fixture, ".queue"));
        vm.etch(VERIFIER, vm.parseJsonBytes(fixture, ".verifier"));

        registration = abi.encodePacked(
            vm.parseJsonBytes(fixture, ".blsPubkey"),
            vm.parseJsonBytes(fixture, ".xmssPubkey"),
            bytes32(uint256(42)),
            bytes8(uint64(7))
        );
        bytes memory proof = vm.parseJsonBytes(fixture, ".signature");
        payload = abi.encodePacked(registration, uint16(8192), proof);
    }

    function _dequeue() internal returns (bytes memory records) {
        vm.prank(SYSTEM);
        (bool success, bytes memory result) = QUEUE.call("");
        assertTrue(success);
        return result;
    }
}

contract EtherFiNodePQInteropTest is PQInteropSetup {
    function test_realQueueRecordsNodeAndLittleEndianThreshold() public {
        _approve(payload);
        bytes[] memory result = _register(payload);
        assertEq(result.length, 1);
        assertEq(result[0], abi.encode(keccak256(payload)));

        // EIP-8483 takes big-endian ETH on input and emits little-endian ETH on dequeue.
        assertEq(_dequeue(), abi.encodePacked(address(node), registration, hex"0020"));
        assertEq(_dequeue().length, 0);
    }

    function test_rejectsAnEmptyVRFRootTheQueueWouldAccept() public {
        bytes memory empty = payload;
        for (uint256 i = 88; i < 128; ++i) {
            empty[i] = 0;
        }
        _approve(empty);
        vm.expectRevert(IEtherFiNode.EmptyPQVRFRoot.selector);
        _register(empty);
        assertFalse(node.pqApproval(key).submitted);

        // The real queue takes the same bytes, so only the node stops them.
        (bool accepted,) = QUEUE.call(empty);
        assertTrue(accepted);
        assertGt(_dequeue().length, 0);
    }

    function test_acceptsAVRFRootWithOnlyOneNonzeroByte() public {
        for (uint256 position = 88; position < 128; position += 39) {
            uint256 snapshot = vm.snapshotState();
            bytes memory data = payload;
            for (uint256 i = 88; i < 128; ++i) {
                data[i] = 0;
            }
            data[position] = 0x01;
            _approve(data);
            _register(data);
            assertGt(_dequeue().length, 0);
            vm.revertToState(snapshot);
        }
    }

    function test_verifierRejectsInvalidProofWithoutConsumingTheApproval() public {
        bytes memory invalid = payload;
        invalid[invalid.length - 1] ^= 0x01;
        _approve(invalid);
        vm.expectRevert();
        _register(invalid);
        assertFalse(node.pqApproval(key).submitted);
        assertEq(_dequeue().length, 0);
    }
}
