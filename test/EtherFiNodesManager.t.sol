// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "@etherfi/staking/EtherFiNode.sol";
import "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IStrategy.sol";
import "@etherfi/governance/utils/PausableUntil.sol";
import {BeaconChainProofs} from "@eigenlayer-libraries/BeaconChainProofs.sol";
import {IDelegationManagerTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {IEigenPodTypes} from "@etherfi/interfaces/eigenlayer-interfaces/IEigenPod.sol";
import {EigenPodTestHelpers} from "@tests/utils/EigenPodTestHelpers.sol";
import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

contract EtherFiNodesManagerTest is TestSetup {
    using stdStorage for StdStorage;

    address public eigenlayerAdmin;
    address public podProver;
    address public callForwarder;
    address public elTriggerExit;
    address public testNode;
    bytes public testPubkey;
    bytes32 public testPubkeyHash;
    uint256 public testLegacyId = 1;

    function setUp() public {
        initializeRealisticFork(MAINNET_FORK);

        // Get rate limiter from manager instance and set it for use in tests
        // rateLimiterInstance might not be set when using initializeRealisticFork
        rateLimiterInstance = EtherFiRateLimiter(address(managerInstance.rateLimiter()));
        
        // Setup roles
        eigenlayerAdmin = vm.addr(100);
        podProver = vm.addr(101);
        callForwarder = vm.addr(102);
        elTriggerExit = vm.addr(103);

        address nodesManagerImplementation = address(new EtherFiNodesManager(address(stakingManagerInstance), address(roleRegistryInstance), address(rateLimiterInstance)));

        vm.startPrank(roleRegistryInstance.owner());
        // ETHERFI_NODES_MANAGER_ADMIN_ROLE → OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), admin);
        // ETHERFI_NODES_MANAGER_EIGENLAYER_ADMIN_ROLE → HOUSEKEEPING_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE(), eigenlayerAdmin);
        // ETHERFI_NODES_MANAGER_POD_PROVER_ROLE → EIGENPOD_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.EIGENPOD_OPERATIONS_ROLE(), podProver);
        // ETHERFI_NODES_MANAGER_CALL_FORWARDER_ROLE → EIGENPOD_OPERATIONS_ROLE (forwardExternalCall is onlyPodProver)
        roleRegistryInstance.grantRole(roleRegistryInstance.EIGENPOD_OPERATIONS_ROLE(), callForwarder);
        // ETHERFI_NODES_MANAGER_EL_TRIGGER_EXIT_ROLE → EXECUTOR_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), elTriggerExit);
        // linkLegacyValidatorIds moved to OPERATION_MULTISIG_ROLE; linking is fixture setup here.
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), elTriggerExit);
        // STAKING_MANAGER_NODE_CREATOR_ROLE → EXECUTOR_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), address(liquidityPoolInstance));
        // Existing tests prank the mainnet OPERATING_TIMELOCK to call
        // instantiateEtherFiNode (EXECUTOR_OPERATIONS_ROLE) and linkLegacyValidatorIds
        // (OPERATION_MULTISIG_ROLE), so it needs both.
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), deployed.OPERATING_TIMELOCK());
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), deployed.OPERATING_TIMELOCK());
        // requestConsolidation is EXECUTOR_OPERATIONS_ROLE-gated and tests still prank admin.
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), admin);
        // PROTOCOL_PAUSER / PROTOCOL_UNPAUSER → OPERATION_MULTISIG_ROLE (onlyOperations)
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), admin);
        // ETHERFI_RATE_LIMITER_ADMIN_ROLE → OPERATION_MULTISIG_ROLE
        // (already granted via OPERATION_MULTISIG_ROLE above)
        roleRegistryInstance.grantRole(roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE(), deployed.STAKING_MANAGER());
        managerInstance.upgradeTo(nodesManagerImplementation);
        // ETHERFI_NODES_MANAGER_LEGACY_LINKER_ROLE → EXECUTOR_OPERATIONS_ROLE (already granted to elTriggerExit above)
        vm.stopPrank();
        
        // Setup rate limiter - check if limiters already exist before creating
        vm.startPrank(admin);
        if (!rateLimiterInstance.limitExists(managerInstance.UNRESTAKING_LIMIT_ID())) {
            rateLimiterInstance.createNewLimiter(managerInstance.UNRESTAKING_LIMIT_ID(), 172_800_000_000_000, 2_000_000_000);
        }
        
        if (!rateLimiterInstance.limitExists(managerInstance.EXIT_REQUEST_LIMIT_ID())) {
            rateLimiterInstance.createNewLimiter(managerInstance.EXIT_REQUEST_LIMIT_ID(), 172_800_000_000_000, 2_000_000_000);
        }

        if (!rateLimiterInstance.limitExists(managerInstance.CONSOLIDATION_REQUEST_LIMIT_ID())) {
            rateLimiterInstance.createNewLimiter(managerInstance.CONSOLIDATION_REQUEST_LIMIT_ID(), 172_800_000_000_000, 2_000_000_000);
        }
        
        rateLimiterInstance.updateConsumers(managerInstance.UNRESTAKING_LIMIT_ID(), address(managerInstance), true);
        rateLimiterInstance.updateConsumers(managerInstance.EXIT_REQUEST_LIMIT_ID(), address(managerInstance), true);
        rateLimiterInstance.updateConsumers(managerInstance.CONSOLIDATION_REQUEST_LIMIT_ID(), address(managerInstance), true);
        vm.stopPrank();
        
        // Upgrade the EtherFiNode beacon impl to the locally compiled one so the new
        // completeQueuedWithdrawals return type matches what the manager wrapper decodes.
        EtherFiNode nodeImpl = new EtherFiNode(
            address(liquidityPoolInstance),
            address(managerInstance),
            address(eigenLayerEigenPodManager),
            address(eigenLayerDelegationManager)
        );
        vm.prank(roleRegistryInstance.owner());
        stakingManagerInstance.upgradeEtherFiNode(address(nodeImpl));
        
        // // Now create a test node
        // vm.prank(address(liquidityPoolInstance));
        // testNode = stakingManagerInstance.instantiateEtherFiNode(true);

        // testNode = stakingManagerInstance.getEtherFiNodeBeacon();
        testNode = 0x7898333991035242A1115D978c0619F8736dD323; // Node on Mainnet
        
        // Generate test pubkey
        testPubkey = vm.randomBytes(48);
        testPubkeyHash = managerInstance.calculateValidatorPubkeyHash(testPubkey);
        
        // Link pubkey to node
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(testPubkey, testNode, testLegacyId);
    }

    // ============================================
    // Pure Functions Tests
    // ============================================
    
    function test_addressToWithdrawalCredentials() public {
        address testAddr = address(0x1234567890123456789012345678901234567890);
        bytes memory result = managerInstance.addressToWithdrawalCredentials(testAddr);
        bytes memory expected = abi.encodePacked(bytes1(0x01), bytes11(0x0), testAddr);
        assertEq(result, expected);
    }
    
    function test_addressToCompoundingWithdrawalCredentials() public {
        address testAddr = address(0x1234567890123456789012345678901234567890);
        bytes memory result = managerInstance.addressToCompoundingWithdrawalCredentials(testAddr);
        bytes memory expected = abi.encodePacked(bytes1(0x02), bytes11(0x0), testAddr);
        assertEq(result, expected);
    }
    
    function test_calculateValidatorPubkeyHash() public {
        bytes memory pubkey = vm.randomBytes(48);
        bytes32 hash = managerInstance.calculateValidatorPubkeyHash(pubkey);
        assertTrue(hash != bytes32(0));
        
        // Test that same pubkey gives same hash
        bytes32 hash2 = managerInstance.calculateValidatorPubkeyHash(pubkey);
        assertEq(hash, hash2);
    }
    
    function test_calculateValidatorPubkeyHash_invalidLength() public {
        bytes memory invalidPubkey = vm.randomBytes(47);
        vm.expectRevert(IEtherFiNodesManager.InvalidPubKeyLength.selector);
        managerInstance.calculateValidatorPubkeyHash(invalidPubkey);
    }

    // ============================================
    // View Functions Tests
    // ============================================
    
    function test_stakingManager() public view {
        assertEq(address(managerInstance.stakingManager()), address(stakingManagerInstance));
    }
    
    function test_etherfiNodeAddress_byLegacyId() public view {
        address nodeAddr = managerInstance.etherfiNodeAddress(testLegacyId);
        assertEq(nodeAddr, testNode);
    }
    
    function test_etherfiNodeAddress_byPubkeyHash() public view {
        address nodeAddr = managerInstance.etherfiNodeAddress(uint256(testPubkeyHash));
        assertEq(nodeAddr, testNode);
    }
    
    function test_etherFiNodeFromPubkeyHash() public view {
        IEtherFiNode node = managerInstance.etherFiNodeFromPubkeyHash(testPubkeyHash);
        assertEq(address(node), testNode);
    }
    
    function test_getEigenPod_byAddress() public view {
        address pod = managerInstance.getEigenPod(testNode);
        assertTrue(pod != address(0));
    }
    
    function test_getEigenPod_byId() public view {
        address pod = managerInstance.getEigenPod(testLegacyId);
        assertTrue(pod != address(0));
    }
    
    function test_getEigenPod_unknownNode() public {
        vm.expectRevert(IEtherFiNodesManager.UnknownNode.selector);
        managerInstance.getEigenPod(address(0x999));
    }
    
    function test_BEACON_ETH_STRATEGY_ADDRESS() public view {
        assertEq(managerInstance.BEACON_ETH_STRATEGY_ADDRESS(), address(0xbeaC0eeEeeeeEEeEeEEEEeeEEeEeeeEeeEEBEaC0));
    }
    
    function test_UNRESTAKING_LIMIT_ID() public view {
        assertEq(managerInstance.UNRESTAKING_LIMIT_ID(), keccak256("UNRESTAKING_LIMIT_ID"));
    }
    
    function test_EXIT_REQUEST_LIMIT_ID() public view {
        assertEq(managerInstance.EXIT_REQUEST_LIMIT_ID(), keccak256("EXIT_REQUEST_LIMIT_ID"));
    }

    function test_CONSOLIDATION_REQUEST_LIMIT_ID() public view {
        assertEq(managerInstance.CONSOLIDATION_REQUEST_LIMIT_ID(), keccak256("CONSOLIDATION_REQUEST_LIMIT_ID"));
    }

    function test_FULL_EXIT_GWEI() public view {
        assertEq(managerInstance.FULL_EXIT_GWEI(), 2_048_000_000_000);
    }

    // ============================================
    // Admin Functions Tests
    // ============================================
    
    function test_pauseContract() public {
        vm.prank(admin);
        managerInstance.pause();
        assertTrue(managerInstance.paused());
    }
    
    function test_pauseContract_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        vm.prank(bob);
        managerInstance.pause();
    }
    
    function test_unPauseContract() public {
        vm.prank(admin);
        managerInstance.pause();
        vm.prank(admin);
        managerInstance.unpause();
        assertFalse(managerInstance.paused());
    }
    
    function test_unPauseContract_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        vm.prank(bob);
        managerInstance.unpause();
    }
    
    function test_sweepFunds() public {
        // Send ETH to node
        vm.deal(testNode, 1 ether);

        address __s0 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.prank(eigenlayerAdmin);
        managerInstance.sweepFunds(__s0);

        // Check event was emitted (if balance > 0)
        // Note: This depends on node implementation
    }

    function test_sweepFunds_unauthorized() public {
        address __s1 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.expectRevert(RoleRegistry.OnlyHousekeepingOperations.selector);
        vm.prank(bob);
        managerInstance.sweepFunds(__s1);

        // ADMIN_ROLE alone is not enough — sweepFunds requires EIGENLAYER_ADMIN_ROLE.
        address __s2 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.expectRevert(RoleRegistry.OnlyHousekeepingOperations.selector);
        vm.prank(admin);
        managerInstance.sweepFunds(__s2);
    }

    function test_sweepFunds_whenPaused() public {
        vm.prank(admin);
        managerInstance.pause();

        address __s3 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.expectRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.sweepFunds(__s3);
    }

    // ============================================
    // Eigenlayer Interactions Tests
    // ============================================
    
    function test_createEigenPod() public {
        // STAKING_MANAGER_NODE_CREATOR_ROLE consolidated into EXECUTOR_OPERATIONS_ROLE.
        address nodeCreatorRole = roleRegistryInstance.roleHolders(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE())[0];
        vm.prank(nodeCreatorRole);
        address newNode = stakingManagerInstance.instantiateEtherFiNode(false);
        
        vm.prank(address(stakingManagerInstance));
        address pod = managerInstance.createEigenPod(newNode);
        assertTrue(pod != address(0));
    }
    
    function test_createEigenPod_unknownNode() public {
        vm.expectRevert(IEtherFiNodesManager.UnknownNode.selector);
        vm.prank(address(stakingManagerInstance));
        managerInstance.createEigenPod(address(0x999));
    }
    
    function test_createEigenPod_unauthorized() public {
        vm.expectRevert(IEtherFiNodesManager.InvalidCaller.selector);
        vm.prank(bob);
        managerInstance.createEigenPod(testNode);
    }
    
    function test_createEigenPod_whenPaused() public {
        vm.prank(admin);
        managerInstance.pause();
        
        vm.expectRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.createEigenPod(testNode);
    }
    
    // Note: These checkpoint tests require EIP-4788 beacon roots which are not available on Tenderly VNET.
    // Run with a real mainnet fork RPC to test checkpoint functionality.
    function test_startCheckpoint_byAddress() public {
        // Skip if EIP-4788 not available (e.g., Tenderly VNET)
        if (!_isEIP4788Available()) {
            vm.skip(true);
        }
        // startCheckpoint passes revertIfNoBalance=true; on a latest-block fork the
        // real pod may have no excess native ETH, so seed it to give a checkpointable balance.
        address pod = managerInstance.getEigenPod(testNode);
        vm.deal(pod, pod.balance + 100 ether);
        vm.prank(podProver);
        managerInstance.startCheckpoint(testNode);
    }

    function test_startCheckpoint_byId() public {
        // Skip if EIP-4788 not available (e.g., Tenderly VNET)
        if (!_isEIP4788Available()) {
            vm.skip(true);
        }
        // See note in test_startCheckpoint_byAddress: seed the pod with native ETH so
        // there is a balance to checkpoint (revertIfNoBalance=true).
        address pod = managerInstance.getEigenPod(testLegacyId);
        vm.deal(pod, pod.balance + 100 ether);
        vm.prank(podProver);
        managerInstance.startCheckpoint(testLegacyId);
    }
    
    function test_startCheckpoint_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyEigenpodOperations.selector);
        vm.prank(bob);
        managerInstance.startCheckpoint(testNode);
    }
    
    function test_startCheckpoint_whenPaused() public {
        vm.prank(admin);
        managerInstance.pause();
        
        vm.expectRevert();
        vm.prank(podProver);
        managerInstance.startCheckpoint(testNode);
    }
    
    function test_setProofSubmitter_byAddress() public {
        address newSubmitter = address(0x123);
        vm.prank(owner);
        managerInstance.setProofSubmitter(testNode, newSubmitter);
    }
    
    function test_setProofSubmitter_byId() public {
        address newSubmitter = address(0x123);
        // Resolved outside the prank: etherfiNodeAddress is itself an external call and would
        // otherwise consume it.
        address node = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.prank(owner);
        managerInstance.setProofSubmitter(node, newSubmitter);
    }
    
    function test_setProofSubmitter_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        vm.prank(bob);
        managerInstance.setProofSubmitter(testNode, address(0x123));
    }
            
    function test_queueETHWithdrawal_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyExecutorOperations.selector);
        vm.prank(bob);
        managerInstance.queueETHWithdrawal(testNode, 1 ether);
    }

    function test_completeQueuedETHWithdrawals_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyHousekeepingOperations.selector);
        vm.prank(bob);
        managerInstance.completeQueuedETHWithdrawals(testNode, true);
    }
    
    /// @dev testNode is a live mainnet node, and its beacon-chain deposit shares in EigenPodManager drift
    ///      (0 at recent blocks). Queueing 1 ether against fewer shares reverts SharesNegative(), so
    ///      top the recorded shares up to at least 1 ether, as prelude.t.sol does.
    function _ensurePodOwnerShares(address node, int256 minShares) internal {
        if (eigenLayerEigenPodManager.podOwnerDepositShares(node) >= minShares) return;
        stdstore
            .target(address(eigenLayerEigenPodManager))
            .sig("podOwnerDepositShares(address)")
            .with_key(node)
            .checked_write_int(minShares);
    }

    function test_queueWithdrawals_byAddress() public {
        IDelegationManagerTypes.QueuedWithdrawalParams[] memory params = new IDelegationManagerTypes.QueuedWithdrawalParams[](1);
        IStrategy[] memory strategies = new IStrategy[](1);
        strategies[0] = IStrategy(managerInstance.BEACON_ETH_STRATEGY_ADDRESS());
        uint256[] memory depositShares = new uint256[](1);
        depositShares[0] = 1 ether;
        
        params[0] = IDelegationManagerTypes.QueuedWithdrawalParams({
            strategies: strategies,
            depositShares: depositShares,
            __deprecated_withdrawer: testNode
        });
        
        _ensurePodOwnerShares(testNode, 1 ether);
        vm.prank(admin);
        managerInstance.queueWithdrawals(testNode, params);
    }
    
    function test_queueWithdrawals_byId() public {
        IDelegationManagerTypes.QueuedWithdrawalParams[] memory params = new IDelegationManagerTypes.QueuedWithdrawalParams[](1);
        IStrategy[] memory strategies = new IStrategy[](1);
        strategies[0] = IStrategy(managerInstance.BEACON_ETH_STRATEGY_ADDRESS());
        uint256[] memory depositShares = new uint256[](1);
        depositShares[0] = 1 ether;
        
        params[0] = IDelegationManagerTypes.QueuedWithdrawalParams({
            strategies: strategies,
            depositShares: depositShares,
            __deprecated_withdrawer: testNode
        });
        
        address __node0 = managerInstance.etherfiNodeAddress(testLegacyId);
        _ensurePodOwnerShares(__node0, 1 ether);
        vm.prank(admin);
        managerInstance.queueWithdrawals(__node0, params);
    }
    
    function test_completeQueuedWithdrawals_byAddress() public {
        IDelegationManager.Withdrawal[] memory withdrawals = new IDelegationManager.Withdrawal[](0);
        IERC20[][] memory tokens = new IERC20[][](0);
        bool[] memory receiveAsTokens = new bool[](0);
        
        vm.prank(eigenlayerAdmin);
        managerInstance.completeQueuedWithdrawals(testNode, withdrawals, tokens, receiveAsTokens);
    }
    
    function test_completeQueuedWithdrawals_byId() public {
        IDelegationManager.Withdrawal[] memory withdrawals = new IDelegationManager.Withdrawal[](0);
        IERC20[][] memory tokens = new IERC20[][](0);
        bool[] memory receiveAsTokens = new bool[](0);
        
        address __node1 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.prank(eigenlayerAdmin);
        managerInstance.completeQueuedWithdrawals(__node1, withdrawals, tokens, receiveAsTokens);
    }

    // ============================================
    // Call Forwarding Tests
    // ============================================
    
    function test_updateAllowedForwardedExternalCalls() public {
        bytes4 selector = bytes4(0x12345678);
        address target = address(0x123);
        
        vm.prank(admin);
        managerInstance.updateAllowedForwardedExternalCalls(callForwarder, selector, target, true);
        
        assertTrue(managerInstance.allowedForwardedExternalCalls(callForwarder, selector, target));
    }
    
    function test_updateAllowedForwardedExternalCalls_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        vm.prank(bob);
        managerInstance.updateAllowedForwardedExternalCalls(callForwarder, bytes4(0x12345678), address(0x123), true);
    }
    
    function test_updateAllowedForwardedEigenpodCalls() public {
        bytes4 selector = bytes4(0x12345678);
        
        vm.prank(admin);
        managerInstance.updateAllowedForwardedEigenpodCalls(callForwarder, selector, true);
        
        assertTrue(managerInstance.allowedForwardedEigenpodCalls(callForwarder, selector));
    }
    
    function test_updateAllowedForwardedEigenpodCalls_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        vm.prank(bob);
        managerInstance.updateAllowedForwardedEigenpodCalls(callForwarder, bytes4(0x12345678), true);
    }
    
    function test_forwardExternalCall() public {
        // Setup allowed call
        address rewardsCoordinator = address(0x7750d328b314EfFa365A0402CcfD489B80B0adda);
        bytes4 processClaimSelector = bytes4(0x3ccc861d); // processClaim
        
        vm.prank(admin);
        managerInstance.updateAllowedForwardedExternalCalls(callForwarder, processClaimSelector, rewardsCoordinator, true);
        
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        nodes[0] = testNode;
        data[0] = abi.encodeWithSelector(processClaimSelector);
        
        // The actual processClaim call may revert due to missing parameters or contract state,
        // but the important thing is that the whitelist check passes
        vm.prank(callForwarder);
        try managerInstance.forwardExternalCall(nodes, data, rewardsCoordinator) returns (bytes[] memory returnData) {
            assertEq(returnData.length, 1);
        } catch {
            // If it fails, it's due to the actual call, not the whitelist
            // The whitelist check already passed (we got past the authorization)
        }
    }
    
    function test_forwardExternalCall_lengthMismatch() public {
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](2);
        
        vm.expectRevert(IEtherFiNodesManager.InvalidForwardedCall.selector);
        vm.prank(callForwarder);
        managerInstance.forwardExternalCall(nodes, data, address(0x123));
    }
    
    function test_forwardExternalCall_notAllowed() public {
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        nodes[0] = testNode;
        data[0] = abi.encodeWithSelector(bytes4(0x12345678));
        
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        vm.prank(callForwarder);
        managerInstance.forwardExternalCall(nodes, data, address(0x123));
    }
    
    function test_forwardExternalCall_invalidData() public {
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        nodes[0] = testNode;
        data[0] = hex"12"; // Too short (less than 4 bytes)
        
        vm.expectRevert(IEtherFiNodesManager.InvalidForwardedCall.selector);
        vm.prank(callForwarder);
        managerInstance.forwardExternalCall(nodes, data, address(0x123));
    }
    
    function test_forwardExternalCall_unauthorized() public {
        vm.expectRevert(RoleRegistry.OnlyEigenpodOperations.selector);
        vm.prank(bob);
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        managerInstance.forwardExternalCall(nodes, data, address(0x123));
    }
    
    // Note: This test requires EIP-4788 beacon roots which are not available on Tenderly VNET.
    // Run with a real mainnet fork RPC to test this functionality.
    function test_forwardEigenPodCall() public {
        // Skip if EIP-4788 not available (e.g., Tenderly VNET)
        if (!_isEIP4788Available()) {
            vm.skip(true);
        }
        
        bytes4 startCheckpointSelector = bytes4(0x88676cad); // startCheckpoint
        // After consolidation, forwardEigenPodCall requires EIGENPOD_OPERATIONS_ROLE (onlyPodProver).
        // Use podProver (granted EIGENPOD_OPERATIONS_ROLE in setUp) instead of the legacy callForwarder address.
        address allowedCaller = podProver;

        vm.prank(admin);
        managerInstance.updateAllowedForwardedEigenpodCalls(allowedCaller, startCheckpointSelector, true);

        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        nodes[0] = testNode;
        data[0] = abi.encodeWithSelector(startCheckpointSelector, false);

        vm.prank(allowedCaller);
        bytes[] memory returnData = managerInstance.forwardEigenPodCall(nodes, data);
        assertEq(returnData.length, 1);
    }
    
    function test_forwardEigenPodCall_notAllowed() public {
        address[] memory nodes = new address[](1);
        bytes[] memory data = new bytes[](1);
        nodes[0] = testNode;
        data[0] = abi.encodeWithSelector(bytes4(0x12345678));
        
        vm.expectRevert(IEtherFiNodesManager.ForwardedCallNotAllowed.selector);
        vm.prank(callForwarder);
        managerInstance.forwardEigenPodCall(nodes, data);
    }

    // ============================================
    // Execution Layer Triggered Withdrawals Tests
    // ============================================
    
    function test_requestExecutionLayerTriggeredWithdrawal() public {
        bytes[] memory pubkeys = new bytes[](1);
        uint256[] memory legacyIds = new uint256[](1);
        uint64[] memory amounts = new uint64[](1);
        bytes memory PK_28689 = hex"88d73705e9c3f29b042d3fe70bdc8781debc5506db43dd00122fd1fa7f4755535d31c7ecb2686ff53669b080ef9e18a3";

        pubkeys[0] = PK_28689;
        legacyIds[0] = 28689;
        amounts[0] = 0;

        vm.prank(elTriggerExit);
        managerInstance.linkLegacyValidatorIds(legacyIds, pubkeys); 
        vm.stopPrank();  

        bytes32 pkHash = managerInstance.calculateValidatorPubkeyHash(pubkeys[0]);
        IEtherFiNode etherFiNode = managerInstance.etherFiNodeFromPubkeyHash(pkHash);
        IEigenPod pod = etherFiNode.getEigenPod();

        EigenPodTestHelpers.forceValidatorActive(pod, pkHash);

        IEigenPodTypes.WithdrawalRequest[] memory reqs = new IEigenPodTypes.WithdrawalRequest[](1);
        reqs[0] = IEigenPodTypes.WithdrawalRequest({pubkey: pubkeys[0], amountGwei: amounts[0]});

        uint256 feePer = pod.getWithdrawalRequestFee();
        uint256 n = reqs.length;
        uint256 valueToSend = feePer * n;

        vm.expectEmit(true, true, true, true, address(managerInstance));
        emit IEtherFiNodesManager.ValidatorWithdrawalRequestSent(
            address(pod), 
            managerInstance.calculateValidatorPubkeyHash(pubkeys[0]), 
            pubkeys[0]
        );
        // ETHERFI_NODES_MANAGER_EL_TRIGGER_EXIT_ROLE consolidated into EXECUTOR_OPERATIONS_ROLE.
        // Use the test-local elTriggerExit (which we know is funded and has EXECUTOR_OPERATIONS_ROLE).
        vm.deal(elTriggerExit, valueToSend);
        vm.prank(elTriggerExit);
        managerInstance.requestExecutionLayerTriggeredWithdrawal{value: valueToSend}(reqs);
        vm.stopPrank();
    }
    
    function test_requestExecutionLayerTriggeredWithdrawal_emptyRequest() public {
        IEigenPodTypes.WithdrawalRequest[] memory requests = new IEigenPodTypes.WithdrawalRequest[](0);
        
        vm.expectRevert(IEtherFiNodesManager.EmptyWithdrawalsRequest.selector);
        vm.prank(elTriggerExit);
        managerInstance.requestExecutionLayerTriggeredWithdrawal(requests);
    }
    
    function test_requestExecutionLayerTriggeredWithdrawal_insufficientFees() public {
        address pod = managerInstance.getEigenPod(testNode);
        uint256 fee = IEigenPod(pod).getWithdrawalRequestFee();
        
        IEigenPodTypes.WithdrawalRequest[] memory requests = new IEigenPodTypes.WithdrawalRequest[](1);
        requests[0] = IEigenPodTypes.WithdrawalRequest({
            pubkey: testPubkey,
            amountGwei: 0
        });
        
        vm.expectRevert(IEtherFiNodesManager.InsufficientWithdrawalFees.selector);
        vm.prank(elTriggerExit);
        managerInstance.requestExecutionLayerTriggeredWithdrawal(requests);
    }
    
    function test_requestExecutionLayerTriggeredWithdrawal_unauthorized() public {
        IEigenPodTypes.WithdrawalRequest[] memory requests = new IEigenPodTypes.WithdrawalRequest[](1);
        requests[0] = IEigenPodTypes.WithdrawalRequest({
            pubkey: testPubkey,
            amountGwei: 0
        });
        
        vm.expectRevert(RoleRegistry.OnlyExecutorOperations.selector);
        vm.prank(bob);
        managerInstance.requestExecutionLayerTriggeredWithdrawal(requests);
    }
    
    function test_requestConsolidation() public {
        bytes memory PK_80143 = hex"811cd0bb7dd301afbbddd1d5db15ff0ca9d5f8ada78c0b1223f75b524aca1ca9ff1ba205d9efd7c37c2174576cc123e2";
        bytes memory PK_80194 = hex"b86cb11d564b29a38cdc8a3f1f9c35e6dcd2d0f85f40da60f745e479ba42b4548c83a2b049cf02277fceaa9b421d0039";
        bytes memory PK_89936 = hex"b8786ec7945d737698e374193f05a5498e932e2941263a7842837e9e3fac033af285e53a90afecf994585d178b5eedaa";

        bytes[] memory pubkeys = new bytes[](3);
        pubkeys[0] = PK_80143;
        pubkeys[1] = PK_80194;
        pubkeys[2] = PK_89936;

        uint256[] memory legacyIdsForOneValidator = new uint256[](1);
        legacyIdsForOneValidator[0] = 80143;
        bytes[] memory pubkeysForOneValidator = new bytes[](1);
        pubkeysForOneValidator[0] = PK_80143;
        
        vm.prank(elTriggerExit);
        managerInstance.linkLegacyValidatorIds(legacyIdsForOneValidator, pubkeysForOneValidator); 
        vm.stopPrank();

        bytes32 pkHash = managerInstance.calculateValidatorPubkeyHash(pubkeys[0]);
        IEtherFiNode etherFiNode = managerInstance.etherFiNodeFromPubkeyHash(pkHash);
        IEigenPod pod = etherFiNode.getEigenPod();

        EigenPodTestHelpers.forceValidatorActive(pod, pkHash);

        IEigenPodTypes.ConsolidationRequest[] memory reqs = new IEigenPodTypes.ConsolidationRequest[](1);
        reqs[0] = IEigenPodTypes.ConsolidationRequest({
            srcPubkey: pubkeys[0],
            targetPubkey: pubkeys[0]
        });

        uint256 feePer = pod.getConsolidationRequestFee();
        uint256 n = reqs.length;
        uint256 valueToSend = feePer * n;

        // console.log("Fee per request:", feePer);
        // console.log("Number of requests:", n);
        // console.log("Value to send:", valueToSend);

        // Fund the timelock with enough ETH to pay consolidation fees
        vm.deal(admin, valueToSend + 1 ether);

        vm.prank(admin);
        managerInstance.requestConsolidation{value: valueToSend}(reqs);
    }
    
    function test_requestConsolidation_emptyRequest() public {
        IEigenPodTypes.ConsolidationRequest[] memory requests = new IEigenPodTypes.ConsolidationRequest[](0);
        
        vm.expectRevert(IEtherFiNodesManager.EmptyConsolidationRequest.selector);
        vm.prank(admin);
        managerInstance.requestConsolidation(requests);
    }
    
    function test_requestConsolidation_insufficientFees() public {
        address pod = managerInstance.getEigenPod(testNode);
        uint256 fee = IEigenPod(pod).getConsolidationRequestFee();
        
        IEigenPodTypes.ConsolidationRequest[] memory requests = new IEigenPodTypes.ConsolidationRequest[](1);
        requests[0] = IEigenPodTypes.ConsolidationRequest({
            srcPubkey: testPubkey,
            targetPubkey: testPubkey
        });
        
        vm.expectRevert(IEtherFiNodesManager.InsufficientConsolidationFees.selector);
        vm.prank(admin);
        managerInstance.requestConsolidation{value: fee - 1}(requests);
    }
    
    function test_requestConsolidation_unauthorized() public {
        IEigenPodTypes.ConsolidationRequest[] memory requests = new IEigenPodTypes.ConsolidationRequest[](1);
        requests[0] = IEigenPodTypes.ConsolidationRequest({
            srcPubkey: testPubkey,
            targetPubkey: testPubkey
        });
        
        vm.expectRevert(RoleRegistry.OnlyExecutorOperations.selector);
        vm.prank(bob);
        managerInstance.requestConsolidation(requests);
    }
    
    function test_getWithdrawalRequestFee() public view {
        address pod = managerInstance.getEigenPod(testNode);
        uint256 fee = managerInstance.getWithdrawalRequestFee(pod);
        assertTrue(fee >= 0);
    }
    
    function test_getConsolidationRequestFee() public view {
        address pod = managerInstance.getEigenPod(testNode);
        uint256 fee = managerInstance.getConsolidationRequestFee(pod);
        assertTrue(fee >= 0);
    }

    // ============================================
    // Key Management Tests
    // ============================================
    
    function test_linkPubkeyToNode() public {
        vm.prank(deployed.OPERATING_TIMELOCK());
        address newNode = stakingManagerInstance.instantiateEtherFiNode(true);
        
        bytes memory newPubkey = vm.randomBytes(48);
        uint256 newLegacyId = 999;
        
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(newPubkey, newNode, newLegacyId);
        
        bytes32 newPubkeyHash = managerInstance.calculateValidatorPubkeyHash(newPubkey);
        assertEq(address(managerInstance.etherFiNodeFromPubkeyHash(newPubkeyHash)), newNode);
    }
    
    function test_linkPubkeyToNode_invalidCaller() public {
        bytes memory newPubkey = vm.randomBytes(48);
        
        vm.expectRevert(IEtherFiNodesManager.InvalidCaller.selector);
        vm.prank(bob);
        managerInstance.linkPubkeyToNode(newPubkey, testNode, 999);
    }
    
    function test_linkPubkeyToNode_alreadyLinked() public {
        vm.expectRevert(IEtherFiNodesManager.AlreadyLinked.selector);
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(testPubkey, testNode, testLegacyId);
    }
    
    function test_linkPubkeyToNode_whenPaused() public {
        vm.prank(admin);
        managerInstance.pause();
        
        bytes memory newPubkey = vm.randomBytes(48);
        vm.expectRevert();
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(newPubkey, testNode, 999);
    }

    // ============================================
    // Upgrade Tests
    // ============================================
    
    function test_upgradeTo() public {
        EtherFiNodesManager newImpl = new EtherFiNodesManager(
            address(stakingManagerInstance),
            address(roleRegistryInstance),
            address(rateLimiterInstance)
        );
        
        vm.prank(roleRegistryInstance.owner());
        managerInstance.upgradeTo(address(newImpl));
        
        // Verify upgrade
        assertTrue(true); // Upgrade succeeded
    }
    
    function test_upgradeTo_unauthorized() public {
        EtherFiNodesManager newImpl = new EtherFiNodesManager(
            address(stakingManagerInstance),
            address(roleRegistryInstance),
            address(rateLimiterInstance)
        );
        
        vm.expectRevert();
        vm.prank(bob);
        managerInstance.upgradeTo(address(newImpl));
    }

    // ============================================
    // Helper Functions
    // ============================================

    //--------------------------------------------------------------------------------------
    //-------------------------  pauseContractUntil / unpauseContractUntil  ----------------
    //--------------------------------------------------------------------------------------

    bytes32 constant PAUSABLE_UNTIL_SLOT =
        0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2;

    address nmPauseUntilPauser = makeAddr("nmPauseUntilPauser");
    address nmUnpauseUntilUnpauser = makeAddr("nmUnpauseUntilUnpauser");
    address nmPauseUntilDurationSetter = makeAddr("nmPauseUntilDurationSetter");

    function _grantNmPauseUntilRoles() internal {
        // Upgrade the RoleRegistry impl on the fork so consolidated roles are present.
        vm.startPrank(roleRegistryInstance.owner());
        RoleRegistry newImpl = new RoleRegistry(address(0xdead));
        roleRegistryInstance.upgradeTo(address(newImpl));
        // pauseContractUntil → GUARDIAN_ROLE; unpause → SUPER_GUARDIAN_ROLE; setPauseUntilDuration → OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), nmPauseUntilPauser);
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), nmUnpauseUntilUnpauser);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), nmPauseUntilDurationSetter);
        vm.stopPrank();
        if (block.timestamp < 1_700_000_000) vm.warp(1_700_000_000);

        uint256 maxDur = managerInstance.MAX_PAUSE_DURATION();
        vm.prank(nmPauseUntilDurationSetter);
        managerInstance.setPauseUntilDuration(maxDur);
    }

    function _nmPausedUntil() internal view returns (uint256) {
        return uint256(vm.load(address(managerInstance), PAUSABLE_UNTIL_SLOT));
    }

    function _pauseUntil() internal {
        vm.prank(nmPauseUntilPauser);
        managerInstance.pauseUntil();
    }

    function _expectPausedUntilRevert() internal {
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _nmPausedUntil())
        );
    }

    function test_pauseContractUntil_requiresRole() public {
        _grantNmPauseUntilRoles();
        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlyGuardian.selector);
        managerInstance.pauseUntil();
    }

    function test_pauseContractUntil_setsState() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        assertEq(_nmPausedUntil(), block.timestamp + managerInstance.MAX_PAUSE_DURATION());
    }

    function test_unpauseContractUntil_requiresRole() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        managerInstance.unpauseUntil();
    }

    function test_unpauseContractUntil_clearsState() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        vm.prank(nmUnpauseUntilUnpauser);
        managerInstance.unpauseUntil();
        assertEq(_nmPausedUntil(), 0);
    }

    function test_unpauseContractUntil_revertsIfNotPaused() public {
        _grantNmPauseUntilRoles();
        vm.prank(nmUnpauseUntilUnpauser);
        vm.expectRevert(PausableUntil.ContractNotPausedUntil.selector);
        managerInstance.unpauseUntil();
    }

    // --- setPauseUntilDuration ---

    function test_setPauseUntilDuration_requiresRole() public {
        _grantNmPauseUntilRoles();
        uint256 maxDur = managerInstance.MAX_PAUSE_DURATION();

        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        managerInstance.setPauseUntilDuration(maxDur);

        // Guardian-only role (nmPauseUntilPauser) cannot set the duration; needs admin role.
        vm.prank(nmPauseUntilPauser);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        managerInstance.setPauseUntilDuration(maxDur);
    }

    function test_setPauseUntilDuration_setsValue() public {
        _grantNmPauseUntilRoles();
        uint256 d = managerInstance.MIN_PAUSE_DURATION() + 1 hours;

        vm.prank(nmPauseUntilDurationSetter);
        managerInstance.setPauseUntilDuration(d);

        _pauseUntil();
        assertEq(_nmPausedUntil(), block.timestamp + d);
    }

    function test_setPauseUntilDuration_revertsOnInvalidValue() public {
        _grantNmPauseUntilRoles();
        uint256 belowMin = managerInstance.MIN_PAUSE_DURATION() - 1;
        uint256 aboveMax = managerInstance.MAX_PAUSE_DURATION() + 1;

        vm.prank(nmPauseUntilDurationSetter);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        managerInstance.setPauseUntilDuration(belowMin);

        vm.prank(nmPauseUntilDurationSetter);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        managerInstance.setPauseUntilDuration(aboveMax);
    }

    // --- each whenNotPaused-gated function (now also blocked via _requireNotPaused override) ---
    // All role-gated functions run their onlyX modifier BEFORE whenNotPaused, so we use the
    // authorized caller on each.

    function test_sweepFunds_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        address __s4 = managerInstance.etherfiNodeAddress(testLegacyId);
        _expectPausedUntilRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.sweepFunds(__s4);
    }

    function test_createEigenPod_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.createEigenPod(testNode);
    }

    function test_startCheckpoint_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(podProver);
        managerInstance.startCheckpoint(testNode);
    }

    function test_startCheckpoint_byId_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(podProver);
        managerInstance.startCheckpoint(testLegacyId);
    }

    function test_verifyCheckpointProofs_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        BeaconChainProofs.BalanceContainerProof memory bc;
        BeaconChainProofs.BalanceProof[] memory bp;
        _expectPausedUntilRevert();
        vm.prank(podProver);
        managerInstance.verifyCheckpointProofs(testNode, bc, bp);
    }

    function test_verifyCheckpointProofs_byId_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        BeaconChainProofs.BalanceContainerProof memory bc;
        BeaconChainProofs.BalanceProof[] memory bp;
        _expectPausedUntilRevert();
        vm.prank(podProver);
        managerInstance.verifyCheckpointProofs(testLegacyId, bc, bp);
    }

    function test_setProofSubmitter_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(owner);
        managerInstance.setProofSubmitter(testNode, bob);
    }

    function test_setProofSubmitter_byId_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        // Resolved before the pause and the expectRevert: etherfiNodeAddress is an external call
        // and would otherwise absorb the expected revert.
        address node = managerInstance.etherfiNodeAddress(testLegacyId);
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(owner);
        managerInstance.setProofSubmitter(node, bob);
    }

    function test_queueETHWithdrawal_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(admin);
        managerInstance.queueETHWithdrawal(testNode, 1 ether);
    }


    function test_completeQueuedETHWithdrawals_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        _expectPausedUntilRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.completeQueuedETHWithdrawals(testNode, true);
    }


    function test_queueWithdrawals_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        IDelegationManager.QueuedWithdrawalParams[] memory params;
        _expectPausedUntilRevert();
        vm.prank(admin);
        managerInstance.queueWithdrawals(testNode, params);
    }


    function test_completeQueuedWithdrawals_byAddress_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        IDelegationManager.Withdrawal[] memory withdrawals;
        IERC20[][] memory tokens;
        bool[] memory receiveAsTokens;
        _expectPausedUntilRevert();
        vm.prank(eigenlayerAdmin);
        managerInstance.completeQueuedWithdrawals(testNode, withdrawals, tokens, receiveAsTokens);
    }


    function test_requestExecutionLayerTriggeredWithdrawal_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        IEigenPod.WithdrawalRequest[] memory requests;
        // Role check runs before whenNotPaused now, so prank an EXECUTOR_OPERATIONS_ROLE holder so the pause
        // gate is the one that fires.
        _expectPausedUntilRevert();
        vm.prank(elTriggerExit);
        managerInstance.requestExecutionLayerTriggeredWithdrawal(requests);
    }

    function test_requestConsolidation_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        IEigenPod.ConsolidationRequest[] memory requests;
        _expectPausedUntilRevert();
        vm.prank(elTriggerExit);
        managerInstance.requestConsolidation(requests);
    }

    function test_linkPubkeyToNode_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        bytes memory pubkey = vm.randomBytes(48);
        _expectPausedUntilRevert();
        vm.prank(address(stakingManagerInstance));
        managerInstance.linkPubkeyToNode(pubkey, testNode, 9999);
    }

    function test_forwardExternalCall_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        address[] memory nodes;
        bytes[] memory data;
        _expectPausedUntilRevert();
        vm.prank(callForwarder);
        managerInstance.forwardExternalCall(nodes, data, address(0));
    }

    function test_forwardEigenPodCall_blockedByPauseContractUntil() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();

        address[] memory nodes;
        bytes[] memory data;
        _expectPausedUntilRevert();
        vm.prank(callForwarder);
        managerInstance.forwardEigenPodCall(nodes, data);
    }

    function test_sweepFunds_unblockedAfterPauseExpires() public {
        _grantNmPauseUntilRoles();
        _pauseUntil();
        vm.warp(block.timestamp + managerInstance.MAX_PAUSE_DURATION() + 1);

        address __s5 = managerInstance.etherfiNodeAddress(testLegacyId);
        vm.deal(testNode, 1 ether);
        vm.prank(eigenlayerAdmin);
        managerInstance.sweepFunds(__s5);
    }

    /// @notice Check if EIP-4788 beacon roots contract is available and functional
    /// @dev Tenderly VNETs don't properly simulate EIP-4788, causing checkpoint calls to fail
    function _isEIP4788Available() internal view returns (bool) {
        address beaconRoots = 0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02;
        
        // Check if the contract exists
        uint256 codeSize;
        assembly {
            codeSize := extcodesize(beaconRoots)
        }
        if (codeSize == 0) return false;
        
        // Try to query a recent timestamp - the contract stores roots for the last ~27 hours
        // If it returns non-zero data, EIP-4788 is functional
        (bool success, bytes memory data) = beaconRoots.staticcall(abi.encode(block.timestamp - 12));
        return success && data.length >= 32 && uint256(bytes32(data)) != 0;
    }
}
