// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "@tests/behaviour-tests/prelude.t.sol";
import "@etherfi/interfaces/IDepositContract.sol";

/// @notice LiquidityPool.fundValidators called directly by an oracle-operations key: the leg after
///         the 1 ETH deposit and later top-ups, sized per call. The oracle path through
///         EtherFiAdmin is covered in oracle-podless-funding.t.sol.
contract ValidatorFundingTest is PreludeTest {

    address spawner = vm.addr(0x70B0F1);
    address operator = vm.addr(0x70B0F2);

    struct Validator {
        address node;
        bytes creds;
        bytes pubkey;
        bytes32 pubkeyHash;
    }

    //--------------------------------------------------------------------------------------
    //-------------------------------------  HELPERS  --------------------------------------
    //--------------------------------------------------------------------------------------

    function _registerOperator() internal {
        vm.prank(admin);
        liquidityPool.registerValidatorSpawner(spawner);
        vm.prank(admin);
        nodeOperatorManager.addToWhitelist(operator);
        vm.prank(operator);
        nodeOperatorManager.registerNodeOperator("test_ipfs_hash", 1000);
        fundContract(address(liquidityPool), 10000 ether);
    }

    /// @dev Registers a validator on a new pod-less node and sends its 1 ETH leg.
    function _newValidator() internal returns (Validator memory v) {
        return _newValidator(false);
    }

    function _newValidator(bool withPod) internal returns (Validator memory v) {
        vm.deal(operator, 1 ether);
        vm.prank(operator);
        uint256 bidId = auctionManager.createBid{value: 0.1 ether}(1, 0.1 ether)[0];

        vm.prank(admin);
        v.node = stakingManager.instantiateEtherFiNode(withPod);
        address target = withPod ? address(IEtherFiNode(v.node).getEigenPod()) : v.node;
        v.creds = abi.encodePacked(bytes1(0x02), bytes11(0x0), target);
        v.pubkey = vm.randomBytes(48);
        v.pubkeyHash = etherFiNodesManager.calculateValidatorPubkeyHash(v.pubkey);
        bytes memory signature = vm.randomBytes(96);

        IStakingManager.DepositData memory createData = IStakingManager.DepositData({
            publicKey: v.pubkey,
            signature: signature,
            depositDataRoot: depositDataRootGenerator.generateDepositDataRoot(v.pubkey, signature, v.creds, 1 ether),
            ipfsHashForEncryptedValidatorKey: "test_ipfs_hash"
        });
        vm.prank(spawner);
        liquidityPool.batchRegister(toArray(createData), toArray_u256(bidId), v.node);
        vm.prank(admin);
        liquidityPool.batchCreateBeaconValidators(toArray(createData), toArray_u256(bidId), v.node);
    }

    function _fund(bytes memory pubkey, uint256 amount) internal {
        IStakingManager.ValidatorFunding[] memory f = toFundings(pubkey, amount);
        vm.prank(LiquidityPool(payable(address(liquidityPool))).etherFiAdminContract());
        liquidityPool.fundValidators(f);
    }

    function _expectFundRevert(bytes memory pubkey, uint256 amount, bytes4 selector) internal {
        IStakingManager.ValidatorFunding[] memory f = toFundings(pubkey, amount);
        vm.prank(LiquidityPool(payable(address(liquidityPool))).etherFiAdminContract());
        vm.expectRevert(selector);
        liquidityPool.fundValidators(f);
    }

    //--------------------------------------------------------------------------------------
    //-------------------------------------  FUNDING  --------------------------------------
    //--------------------------------------------------------------------------------------

    function test_fund_depositsToNodeCredentialsWithZeroSignature() public {
        _registerOperator();
        Validator memory v = _newValidator();

        bytes memory zeroSignature = new bytes(96);
        bytes32 root = depositDataRootGenerator.generateDepositDataRoot(v.pubkey, zeroSignature, v.creds, 31 ether);
        uint256 outBefore = liquidityPool.totalValueOutOfLp();
        uint256 inBefore = liquidityPool.totalValueInLp();

        vm.expectCall(
            address(stakingDepositContract),
            31 ether,
            abi.encodeCall(IDepositContract.deposit, (v.pubkey, v.creds, zeroSignature, root))
        );
        vm.expectEmit(true, true, true, true, address(stakingManager));
        emit IStakingManager.validatorConfirmed(v.pubkeyHash, address(liquidityPool), address(liquidityPool), v.pubkey);
        _fund(v.pubkey, 31 ether);

        assertEq(liquidityPool.totalValueOutOfLp(), outBefore + 31 ether);
        assertEq(liquidityPool.totalValueInLp(), inBefore - 31 ether);
    }

    /// @dev Expects one deposit of `amount` to `v`'s pubkey carrying `creds`, with a zeroed signature.
    function _expectDepositTo(Validator memory v, bytes memory creds, uint256 amount) internal {
        bytes memory zeroSignature = new bytes(96);
        bytes32 root = depositDataRootGenerator.generateDepositDataRoot(v.pubkey, zeroSignature, creds, amount);
        vm.expectCall(
            address(stakingDepositContract), amount, abi.encodeCall(IDepositContract.deposit, (v.pubkey, creds, zeroSignature, root))
        );
    }

    /// A pod retired after the 1 ETH leg still receives the funding: the credentials baked in at
    /// creation name the pod, and retirement changes its restaking status, not its address.
    function test_fund_retiredPodStillReceivesFundingAtPodCredentials() public {
        _registerOperator();
        Validator memory v = _newValidator(true);
        address pod = address(IEtherFiNode(v.node).getEigenPod());
        vm.mockCall(pod, abi.encodeWithSignature("restakingDisabled()"), abi.encode(true));

        _expectDepositTo(v, abi.encodePacked(bytes1(0x02), bytes11(0x0), pod), 31 ether);
        _fund(v.pubkey, 31 ether);
        vm.clearMockedCalls();
    }

    /// A legacy node missing from StakingManager.deployedEtherFiNodes is still funded at its own
    /// credentials; the funding path reads the linked node directly instead of the validated resolver.
    function test_fund_legacyNodeMissingFromDeployedSetStillFunded() public {
        _registerOperator();
        Validator memory v = _newValidator(false);
        // deployedEtherFiNodes is the mapping at StakingManager slot 315.
        vm.store(address(stakingManager), keccak256(abi.encode(v.node, uint256(315))), bytes32(0));
        assertFalse(stakingManager.deployedEtherFiNodes(v.node));

        _expectDepositTo(v, v.creds, 31 ether);
        _fund(v.pubkey, 31 ether);
    }

    function test_fund_sameValidatorCanBeToppedUpAgain() public {
        _registerOperator();
        Validator memory v = _newValidator();
        uint256 outBefore = liquidityPool.totalValueOutOfLp();

        _fund(v.pubkey, 31 ether);
        _fund(v.pubkey, 500 ether);
        _fund(v.pubkey, 1 ether);

        assertEq(liquidityPool.totalValueOutOfLp(), outBefore + 532 ether);
    }

    function test_fund_manyValidatorsWithDifferentAmountsInOneCall() public {
        _registerOperator();
        Validator memory a = _newValidator();
        Validator memory b = _newValidator();
        uint256 outBefore = liquidityPool.totalValueOutOfLp();

        IStakingManager.ValidatorFunding[] memory f = new IStakingManager.ValidatorFunding[](2);
        f[0] = IStakingManager.ValidatorFunding({publicKey: a.pubkey, amount: 31 ether});
        f[1] = IStakingManager.ValidatorFunding({publicKey: b.pubkey, amount: 1999 ether});
        vm.prank(LiquidityPool(payable(address(liquidityPool))).etherFiAdminContract());
        liquidityPool.fundValidators(f);

        assertEq(liquidityPool.totalValueOutOfLp(), outBefore + 2030 ether);
    }

    function test_fund_rejectsPubkeyNotLinkedToANode() public {
        _registerOperator();

        _expectFundRevert(vm.randomBytes(48), 31 ether, IStakingManager.UnlinkedPubkey.selector);
    }

    function test_fund_rejectsAmountsTheDepositContractRefuses() public {
        _registerOperator();
        Validator memory v = _newValidator();

        _expectFundRevert(v.pubkey, 0.5 ether, IStakingManager.InvalidFundingAmount.selector);
        _expectFundRevert(v.pubkey, 1 ether + 1, IStakingManager.InvalidFundingAmount.selector);
        _expectFundRevert(v.pubkey, 2048 ether + 1 gwei, IStakingManager.InvalidFundingAmount.selector);
    }

    //--------------------------------------------------------------------------------------
    //--------------------------------  ACCESS CONTROL  ------------------------------------
    //--------------------------------------------------------------------------------------

    /// Only EtherFiAdmin may fund: the live ORACLE_OPERATIONS_ROLE holders (the stake-ops EOA and
    /// the Operating Admin Safe) and an arbitrary address all revert.
    function test_fund_onlyEtherFiAdmin() public {
        IStakingManager.ValidatorFunding[] memory f = toFundings(vm.randomBytes(48), 31 ether);
        address[4] memory callers = [
            0x62A44D2493AfC2B25B51b01706Ed7Ea10cF80e34, // ORACLE_OPERATIONS_ROLE, stake-ops EOA
            0x2aCA71020De61bb532008049e1Bd41E451aE8AdC, // ORACLE_OPERATIONS_ROLE, Operating Admin Safe
            admin,
            makeAddr("rando")
        ];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
            vm.prank(callers[i]);
            liquidityPool.fundValidators(f);
        }
    }

    function test_fund_stakingManagerOnlyAcceptsLiquidityPool() public {
        IStakingManager.ValidatorFunding[] memory f = toFundings(vm.randomBytes(48), 31 ether);
        vm.deal(admin, 31 ether);
        vm.expectRevert(IStakingManager.InvalidCaller.selector);
        vm.prank(admin);
        stakingManager.fundValidators{value: 31 ether}(f);
    }
}
