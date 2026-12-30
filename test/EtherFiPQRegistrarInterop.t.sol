// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQRegistrarSetup} from "@tests/common/PQRegistrarSetup.sol";

/// @dev The fixture pins Ethereum execution-specs bytecode and its first chain 1 validator proof.
contract EtherFiPQRegistrarInteropTest is PQRegistrarSetup {
    address internal constant QUEUE = 0x8b60B223EedAaffD3d87794C0233a8cB540a8483;
    address internal constant VERIFIER = 0xF6CC809047689a1aDf3cee4F53D6F1aA980c8483;
    address internal constant SYSTEM = 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE;

    bytes internal payload;
    bytes internal registration;

    function setUp() public {
        vm.chainId(1);
        string memory fixture = vm.readFile("test/common/eip8483.json");
        vm.etch(QUEUE, vm.parseJsonBytes(fixture, ".queue"));
        vm.etch(VERIFIER, vm.parseJsonBytes(fixture, ".verifier"));
        _setUpRegistrar(QUEUE, VERIFIER);

        registration = abi.encodePacked(
            vm.parseJsonBytes(fixture, ".blsPubkey"),
            vm.parseJsonBytes(fixture, ".xmssPubkey"),
            bytes32(uint256(42)),
            bytes8(uint64(7))
        );
        bytes memory proof = vm.parseJsonBytes(fixture, ".signature");
        payload = abi.encodePacked(registration, uint16(8192), proof);
        _linkAndAllow(payload);
    }

    function test_realQueueRecordsNodeAndLittleEndianThreshold() public {
        _approve(payload);
        vm.prank(operator);
        registrar.register(payload);

        // EIP-8483 takes big-endian ETH on input and emits little-endian ETH on dequeue.
        assertEq(_dequeue(), abi.encodePacked(address(node), registration, hex"0020"));
        assertEq(_dequeue().length, 0);
    }

    function test_verifierRejectsInvalidProofWithoutEnqueueing() public {
        bytes memory invalid = payload;
        invalid[invalid.length - 1] ^= 0x01;
        _approve(invalid);
        vm.expectRevert();
        vm.prank(operator);
        registrar.register(invalid);
        assertEq(_dequeue().length, 0);
    }

    function _dequeue() internal returns (bytes memory records) {
        vm.prank(SYSTEM);
        (bool success, bytes memory result) = QUEUE.call("");
        assertTrue(success);
        return result;
    }
}
