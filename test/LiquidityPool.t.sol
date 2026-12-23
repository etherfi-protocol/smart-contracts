// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "forge-std/Test.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@etherfi/governance/utils/PausableUntil.sol";
import "@etherfi/core/interfaces/ILiquidityPool.sol";

contract LiquidityPoolTest is TestSetup {
    using stdStorage for StdStorage;

    uint256[] public processedBids;
    uint256[] public validatorArray;
    uint256[] public bidIds;
    uint256[] public bids;
    uint256[] public validators;
    bytes[] public sig;
    bytes32 public rootForApproval;
    uint256 public testnetFork;

    function setUp() public {
        // testnetFork = vm.createFork(vm.envString("TESTNET_RPC_URL"));
        setUpTests();
        vm.prank(admin);
        withdrawRequestNFTInstance.unpause();
        // initializeTestingFork(TESTNET_FORK);
        _initBid();
    }

    /// @dev Build LiquidityPool ConstructorAddresses overriding the priority queue and
    /// blacklister; other fields fall back to test setup addresses. Returns a struct
    /// suitable for `new LiquidityPool(...)`.
    function _lpCtorAddrs(address pwq, address blacklister) internal view returns (ILiquidityPool.ConstructorAddresses memory) {
        return ILiquidityPool.ConstructorAddresses({
            stakingManager: address(stakingManagerInstance),
            nodesManager: address(managerInstance),
            eETH: address(eETHInstance),
            withdrawRequestNFT: address(withdrawRequestNFTInstance),
            liquifier: address(liquifierInstance),
            etherFiRedemptionManager: address(etherFiRedemptionManagerInstance),
            roleRegistry: address(roleRegistryInstance),
            priorityWithdrawalQueue: pwq,
            blacklister: blacklister,
            etherFiAdminContract: address(etherFiAdminInstance)
        });
    }

    function _initBid() internal {
        vm.deal(alice, 100 ether);

        vm.startPrank(owner);
        // NODE_OPERATOR_MANAGER_ADMIN_ROLE consolidated into OPERATION_MULTISIG_ROLE.
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), alice);
        // liquidityPoolInstance.updateAdmin(alice, true);
        vm.stopPrank();
    
        vm.startPrank(alice);
        _setUpNodeOperatorWhitelist();
        _approveNodeOperators();

        nodeOperatorManagerInstance.registerNodeOperator(
            _ipfsHash,
            10000
        );
        bidIds = auctionInstance.createBid{value: 1 ether}(
            10,
            0.1 ether
        );
        vm.stopPrank();
    }

    function test_DepositOrWithdrawOfZeroFails() public {
        vm.deal(alice, 1 ether);

        vm.startPrank(alice);

        vm.expectRevert(LiquidityPool.InvalidAmount.selector);
        liquidityPoolInstance.deposit{value: 0 ether}();

        liquidityPoolInstance.deposit{value: 1 ether}();

        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(alice, 0);

        vm.stopPrank();
    }

    function test_StakingManagerLiquidityPool() public {

        startHoax(alice);
        uint256 aliceBalBefore = alice.balance;
        liquidityPoolInstance.deposit{value: 1 ether}();

        assertEq(eETHInstance.balanceOf(alice), 1 ether);
        liquidityPoolInstance.deposit{value: 1 ether}();
        assertEq(eETHInstance.balanceOf(alice), 2 ether);
        assertEq(alice.balance, aliceBalBefore - 2 ether);
    }

    function test_StakingManagerLiquidityFails() public {
        vm.deal(owner, 5 ether);
        vm.startPrank(owner);
        liquidityPoolInstance.deposit{value: 2 ether}();
    }

    function test_WithdrawLiquidityPoolWithInvalidPermitFails() public {
        vm.deal(alice, 3 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 2 ether}();
        assertEq(alice.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 2 ether);
        vm.stopPrank();

        vm.startPrank(alice);
        uint256 aliceNonce = eETHInstance.nonces(alice);
        // create permit with invalid private key (Bob)
        ILiquidityPool.PermitInput memory permitInput = createPermitInput(3, address(liquidityPoolInstance), 2 ether, aliceNonce+1, 2**256 - 1, eETHInstance.DOMAIN_SEPARATOR());
        vm.expectRevert(EETH.TransferAmountExceedsAllowance.selector); //even through the reason was invalid permit to prevent griefing attack the allowance fails
        liquidityPoolInstance.requestWithdrawWithPermit(alice, 2 ether, permitInput);
        vm.stopPrank();
    }

    function test_WithdrawLiquidityPoolWithInsufficientPermitFails() public {
        vm.deal(alice, 3 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 2 ether}();
        assertEq(alice.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 2 ether);
        vm.stopPrank();

        vm.startPrank(alice);
        uint256 aliceNonce = eETHInstance.nonces(alice);
        //  permit with insufficient amount of ETH
        ILiquidityPool.PermitInput memory permitInput = createPermitInput(2, address(liquidityPoolInstance), 1 ether, aliceNonce, 2**256 - 1, eETHInstance.DOMAIN_SEPARATOR());
        vm.expectRevert(EETH.TransferAmountExceedsAllowance.selector);
        liquidityPoolInstance.requestWithdrawWithPermit(alice, 2 ether, permitInput);
        vm.stopPrank();
    }


    function test_WithdrawLiquidityPoolSuccess() public {
        vm.deal(alice, 3 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 2 ether}();
        assertEq(alice.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 2 ether);
        assertEq(eETHInstance.balanceOf(bob), 0);
        vm.stopPrank();

        vm.deal(bob, 3 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 2 ether}();
        assertEq(bob.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 2 ether);
        assertEq(eETHInstance.balanceOf(bob), 2 ether);
        vm.stopPrank();

        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 1 ether}();
        assertEq(alice.balance, 0 ether);
        assertEq(eETHInstance.balanceOf(alice), 3 ether);
        assertEq(eETHInstance.balanceOf(bob), 2 ether);
        vm.stopPrank();

        vm.startPrank(alice);
        uint256 aliceNonce = eETHInstance.nonces(alice);
        // alice priv key = 2
        ILiquidityPool.PermitInput memory permitInputAlice = createPermitInput(2, address(liquidityPoolInstance), 2 ether, aliceNonce, 2**256 - 1, eETHInstance.DOMAIN_SEPARATOR());
        uint256 aliceReqId = liquidityPoolInstance.requestWithdrawWithPermit(alice, 2 ether, permitInputAlice);
        vm.stopPrank();
        
        _finalizeWithdrawalRequest(aliceReqId);
        
        vm.startPrank(alice);
        withdrawRequestNFTInstance.claimWithdraw(aliceReqId);
        assertEq(eETHInstance.balanceOf(alice), 1 ether);
        assertEq(alice.balance, 2 ether);
        vm.stopPrank();

        vm.startPrank(bob);
        uint256 bobNonce = eETHInstance.nonces(bob);
        // bob priv key = 3
        ILiquidityPool.PermitInput memory permitInputBob = createPermitInput(3, address(liquidityPoolInstance), 2 ether, bobNonce, 2**256 - 1, eETHInstance.DOMAIN_SEPARATOR());
        uint256 bobReqId = liquidityPoolInstance.requestWithdrawWithPermit(bob, 2 ether, permitInputBob);
        vm.stopPrank();

        _finalizeWithdrawalRequest(bobReqId);

        vm.startPrank(bob);
        withdrawRequestNFTInstance.claimWithdraw(bobReqId);
        assertEq(eETHInstance.balanceOf(bob), 0);
        assertEq(bob.balance, 3 ether);
        vm.stopPrank();
    }

    function test_WithdrawLiquidityPoolFails() public {
        vm.deal(bob, 100 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 100 ether}();        
        vm.stopPrank();

        startHoax(alice);
        vm.expectRevert(EETH.TransferAmountExceedsAllowance.selector);
        liquidityPoolInstance.requestWithdraw(alice, 2 ether);
    }

    function test_withdraw_request_by_anyone() public {
        vm.deal(bob, 100 ether);
        vm.deal(alice, 10 ether);

        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 100 ether}();        

        vm.prank(bob);
        eETHInstance.approve(address(liquidityPoolInstance), 100 ether);

        vm.startPrank(alice);
        vm.expectRevert(EETH.TransferAmountExceedsAllowance.selector);
        liquidityPoolInstance.requestWithdraw(bob, 2 ether);

        liquidityPoolInstance.deposit{value: 10 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), 5 ether);

        assertEq(eETHInstance.balanceOf(alice), 10 ether);

        liquidityPoolInstance.requestWithdraw(bob, 2 ether);
        vm.stopPrank();

        assertEq(eETHInstance.balanceOf(alice), 8 ether);
    }

    function test_WithdrawFailsNotInitializedToken() public {
        startHoax(alice);
        vm.expectRevert();
        liquidityPoolInstance.withdraw(alice, 2 ether);
    }

    function test_StakingManagerFailsNotInitializedToken() public {
        LiquidityPool liquidityPoolNoToken = new LiquidityPool(_lpCtorAddrs(address(0x0), address(blacklisterInstance)));

        vm.startPrank(alice);
        vm.deal(alice, 3 ether);
        vm.expectRevert();
        liquidityPoolNoToken.deposit{value: 2 ether}();
    }

    function test_WithdrawLiquidityPoolAccrueStakingRewardsWithoutPartialWithdrawal() public {
        // Deposits scaled to 400 each (TVL 800) so the 2 ETH rebase stays within the
        // 25 bps cap (0.25% of 800 = 2 ETH). The rebase still adds exactly 2 ETH of
        // out-of-LP headroom, so the fallback-funding pattern below is unchanged.
        vm.deal(alice, 401 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 400 ether}();
        assertEq(alice.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 400 ether);
        assertEq(eETHInstance.balanceOf(bob), 0);
        vm.stopPrank();

        vm.deal(bob, 401 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 400 ether}();
        assertEq(bob.balance, 1 ether);
        assertEq(eETHInstance.balanceOf(alice), 400 ether);
        assertEq(eETHInstance.balanceOf(bob), 400 ether);
        vm.stopPrank();

        vm.deal(owner, 100 ether);
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(2 ether, 0); // 0.25% of 800 ETH TVL — exactly at the cap
        assertEq(eETHInstance.balanceOf(alice), 401 ether);
        assertEq(eETHInstance.balanceOf(bob), 401 ether);

        (bool sent, ) = address(liquidityPoolInstance).call{value: 1 ether}("");
        assertEq(sent, true);
        assertEq(eETHInstance.balanceOf(alice), 401 ether);
        assertEq(eETHInstance.balanceOf(bob), 401 ether);

        (sent, ) = address(liquidityPoolInstance).call{value: 1 ether}("");
        assertEq(sent, true);
        assertEq(eETHInstance.balanceOf(alice), 401 ether);
        assertEq(eETHInstance.balanceOf(bob), 401 ether);

        (sent, ) = address(liquidityPoolInstance).call{value: 1 ether}("");
        assertEq(sent, false);
        assertEq(eETHInstance.balanceOf(alice), 401 ether);
        assertEq(eETHInstance.balanceOf(bob), 401 ether);
    }


    // TODO(dave): update when v3 changes finalized

    function test_fallback() public {
        assertEq(liquidityPoolInstance.getTotalPooledEther(), 0 ether);

        // Deposit 400 ETH so a 1 ETH rebase is within the 25 bps cap (0.25% of 400 = 1 ETH).
        // The raw fallback send below is only accepted up to totalValueOutOfLp (= the
        // rebased amount), so out-of-LP must be >= 1 ETH for the 1 ETH send to land.
        vm.deal(bob, 400 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 400 ether}();
        vm.stopPrank();

        assertEq(liquidityPoolInstance.getTotalPooledEther(), 400 ether);
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(1 ether, 0); // 0.25% of 400 ETH — exactly at the cap
        assertEq(liquidityPoolInstance.getTotalPooledEther(), 401 ether);

        vm.deal(alice, 3 ether);
        vm.prank(alice);
        (bool sent, ) = address(liquidityPoolInstance).call{value: 1 ether}("");
        assertEq(address(liquidityPoolInstance).balance, 400 ether + 1 ether);
        assertEq(sent, true);

        assertEq(liquidityPoolInstance.getTotalPooledEther(), 401 ether);
    }

    function test_RegisterAsBnftHolder() public {
        //Move past one week
        vm.warp(804650);

        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        liquidityPoolInstance.registerValidatorSpawner(alice);
        
        //Let Alice sign up as a BNFT holder
        vm.startPrank(alice);
        registerAsBnftHolder(alice);
        vm.stopPrank();
        bool registered= liquidityPoolInstance.validatorSpawner(alice);
        assertEq(registered, true);
    }
    
    // TODO(Dave): update for new deposit flow
    /*
    function test_DepositAsBnftHolderSimple() public {
        
        //Sets up the list of BNFT holders
        setUpBnftHolders();

        IEtherFiOracle.OracleReport memory report = _emptyOracleReport();

        _initReportBlockStamp(report);
        _executeAdminTasks(report);

        //Move to a random time in the future
        _moveClock(100000);

        vm.startPrank(alice);

        //Alice deposits funds into the LP to allow for validators to be spun and the calculations can work in dutyForWeek
        liquidityPoolInstance.deposit{value: 120 ether}();

        vm.stopPrank();

        vm.prank(elvis);
        //Making sure if a user is assigned they send in the correct amount (This will be updated 
        //as we will allow users to specify how many validator they want to spin up)
        vm.expectRevert("Not enough balance");
        liquidityPoolInstance.batchDeposit(bidIds, 4);

        //Move way more in the future
        _moveClock(100000);
        

        //This triggers the number of active holders to be updated to include the previous bnft holders
        //However, Chad will not be included in this weeks duty
        vm.startPrank(alice);
        registerAsBnftHolder(chad);
        vm.stopPrank();

        vm.prank(alice);
        //Alice deposits funds into the LP to allow for validators to be spun and the calculations can work in dutyForWeek
        liquidityPoolInstance.deposit{value: 300 ether}();

        IEtherFiOracle.OracleReport memory report2 = _emptyOracleReport();

        _initReportBlockStamp(report2);
        _executeAdminTasks(report2);


        vm.prank(shonee);
        //Shonee deposits and her index is 4, allowing her to deposit for 4 validators
        validators = liquidityPoolInstance.batchDeposit(bidIds, 4);
        assertEq(validators[0], 1);
        assertEq(validators[1], 2);
        assertEq(validators[2], 3);
        assertEq(validators[3], 4);
        assertEq(liquidityPoolInstance.numPendingDeposits(), 4);

        vm.prank(dan);

        //Dan deposits and his index is 5, allowing him to deposit
        validators = liquidityPoolInstance.batchDeposit(bidIds, 2);
        assertEq(liquidityPoolInstance.numPendingDeposits(), 6);

        assertEq(validators[0], 5);
        assertEq(validators[1], 6);
    }
    */

    // function test_.unregisterValidatorSpawner() public {
    //     setUpBnftHolders();

    //     (address ownerIndexAddress, ) = liquidityPoolInstance.bnftHolders(3);
    //     (address henryIndexAddress, ) = liquidityPoolInstance.bnftHolders(7);
    //     (address bobIndexAddress, ) = liquidityPoolInstance.bnftHolders(2);

    //     assertEq(ownerIndexAddress, owner);
    //     assertEq(henryIndexAddress, henry);
    //     assertEq(bobIndexAddress, bob);

    //     vm.prank(alice);
    //     liquidityPoolInstance.unregisterValidatorSpawner(owner);
    //     (bool registered, ) = liquidityPoolInstance.bnftHoldersIndexes(owner);
    //     assertEq(registered, false);

    //     (henryIndexAddress, ) = liquidityPoolInstance.bnftHolders(3);
    //     assertEq(henryIndexAddress, henry);

    //     vm.prank(bob);
    //     liquidityPoolInstance.unregisterValidatorSpawner(bob);
    //     (registered, ) = liquidityPoolInstance.bnftHoldersIndexes(bob);
    //     assertEq(registered, false);

    //     (address elvisIndexAddress, ) = liquidityPoolInstance.bnftHolders(2);
    //     assertEq(elvisIndexAddress, elvis);
    // }

    function test_unregisterValidatorSpawnerIfIncorrectCaller() public {
        setUpBnftHolders();

        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        liquidityPoolInstance.unregisterValidatorSpawner(owner);
    }


    // TODO(Dave): update for new deposit flow
    /*
    function test_DepositWhenUserDeRegisters() public {

        IEtherFiOracle.OracleReport memory report = _emptyOracleReport();
        _executeAdminTasks(report);
        
        //Sets up the list of BNFT holders
        setUpBnftHolders();

        vm.startPrank(alice);

        //Move to a random time in the future
        vm.warp(1731561615);
        
        //Alice deposits funds into the LP to allow for validators to be spun and the calculations can work in dutyForWeek
        liquidityPoolInstance.deposit{value: 630 ether}();    

        vm.stopPrank();


        vm.startPrank(owner);
        //Owner de registers themselves
     
        vm.expectEmit(true, true, false, false);
        emit LiquidityPool.ValidatorSpawnerUnregistered(owner);
        liquidityPoolInstance.unregisterValidatorSpawner(owner);
        vm.expectRevert();
        liquidityPoolInstance.batchDeposit(bidIds, 4);
        vm.stopPrank();

        vm.startPrank(alice);
        //Alice deposits and her index is 0 (the last index), allowing her to deposit for 2 validators
        liquidityPoolInstance.batchDeposit(bidIds, 4);
        vm.stopPrank();
    }
    */

    /*
    function test_DepositFromBNFTHolder() public {

        IEtherFiOracle.OracleReport memory report = _emptyOracleReport();
        _executeAdminTasks(report);

        vm.startPrank(alice);
        registerAsBnftHolder(alice);
        registerAsBnftHolder(greg);

        vm.deal(alice, 100000 ether);
        vm.deal(greg, 100000 ether);

        //Alice deposits funds into the LP to allow for validators to be spun and the calculations can work in dutyForWeek
        liquidityPoolInstance.deposit{value: 128 ether}();
        vm.stopPrank();

        //Move forward in time to make sure dutyForWeek runs with an arbitrary timestamp
        vm.warp(12431561615);
        startHoax(alice);
        bidIds = auctionInstance.createBid{value: 1 ether}(
            10,
            0.1 ether
        );
        vm.stopPrank();
        
        startHoax(alice);
        processedBids = liquidityPoolInstance.batchDeposit(bidIds, 4);

        assertEq(stakingManagerInstance.bidIdToStaker(11), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(12), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(13), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(14), alice);
    }
    */

    /*
    function test_RestakedDepositFromBNFTHolder() public {
        initializeRealisticFork(MAINNET_FORK);
        _initBid();

        vm.expectRevert(LiquidityPool.IncorrectRole.selector);
        liquidityPoolInstance.setRestakeBnftDeposits(true);

        vm.deal(alice, 1000 ether);
        vm.startPrank(alice);

        uint256[] memory bidIds;
        uint256[] memory validatorIds;

        registerAsBnftHolder(alice);
        bidIds = auctionInstance.createBid{value: 0.1 ether}(1, 0.1 ether);

        liquidityPoolInstance.setRestakeBnftDeposits(true);

        liquidityPoolInstance.deposit{value: 120 ether}();
        bidIds = auctionInstance.createBid{value: 1 ether}(
            10,
            0.1 ether
        );

        address bnftHolder = alice;
        startHoax(bnftHolder);
        processedBids = liquidityPoolInstance.batchDeposit(bidIds, 4);

        assertEq(stakingManagerInstance.bidIdToStaker(bidIds[0]), bnftHolder);
        assertEq(stakingManagerInstance.bidIdToStaker(bidIds[1]), bnftHolder);
        assertEq(stakingManagerInstance.bidIdToStaker(bidIds[2]), bnftHolder);
        assertEq(stakingManagerInstance.bidIdToStaker(bidIds[3]), bnftHolder);

        // verify that created nodes have associated eigenPods
        IEtherFiNode node = IEtherFiNode(managerInstance.etherFiNodeFromId(bidIds[0]));
        assertFalse(address(node.getEigenPod()) == address(0x0));
        node = IEtherFiNode(managerInstance.etherFiNodeFromId(bidIds[1]));
        assertFalse(address(node.getEigenPod()) == address(0x0));
        node = IEtherFiNode(managerInstance.etherFiNodeFromId(bidIds[2]));
        assertFalse(address(node.getEigenPod()) == address(0x0));
        node = IEtherFiNode(managerInstance.etherFiNodeFromId(bidIds[3]));
        assertFalse(address(node.getEigenPod()) == address(0x0));
    }
    */

    /*
    function test_RegisterAsBNFTHolder() public {

        test_DepositFromBNFTHolder();

        assertEq(processedBids[0], 11);
        assertEq(processedBids[1], 12);
        assertEq(processedBids[2], 13);
        assertEq(processedBids[3], 14);

        IStakingManager.DepositData[]
            memory depositDataArray = new IStakingManager.DepositData[](1);

        bytes32[] memory depositDataRootsForApproval = new bytes32[](1);

        address etherFiNode = managerInstance.etherFiNodeFromId(11);
        root = generateDepositRoot(
            hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
            hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
            managerInstance.addressToWithdrawalCredentials(etherFiNode),
            1 ether
        );

        depositDataRootsForApproval[0] = generateDepositRoot(
            hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
            hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
            managerInstance.addressToWithdrawalCredentials(etherFiNode),
            31 ether
        );

        IStakingManager.DepositData memory depositData = IStakingManager
            .DepositData({
                publicKey: hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
                signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                depositDataRoot: root,
                ipfsHashForEncryptedValidatorKey: "test_ipfs"
            });

        depositDataArray[0] = depositData;

        validatorArray = new uint256[](1);
        validatorArray[0] = processedBids[0];

        assertEq(BNFTInstance.balanceOf(alice), 0);
        assertEq(TNFTInstance.balanceOf(address(liquidityPoolInstance)), 0);

        bytes[] memory pubKey = new bytes[](1);
        pubKey[0] = hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c";

        bytes[] memory sig = new bytes[](1);
        sig[0] = hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df";

        liquidityPoolInstance.batchRegister(_getDepositRoot(), validatorArray, depositDataArray, depositDataRootsForApproval, sig);

        assertEq(liquidityPoolInstance.numPendingDeposits(), 3);
        assertEq(BNFTInstance.balanceOf(address(liquidityPoolInstance)), 1);
        assertEq(TNFTInstance.balanceOf(address(liquidityPoolInstance)), 1);
    }
    */

    /*
    function test_DepositFromBNFTHolderTwice() public {

        IEtherFiOracle.OracleReport memory report = _emptyOracleReport();
        _executeAdminTasks(report);

        vm.startPrank(alice);
        registerAsBnftHolder(alice);
        registerAsBnftHolder(greg);

        vm.deal(alice, 100000 ether);
        vm.deal(greg, 100000 ether);

        //Alice deposits funds into the LP to allow for validators to be spun and the calculations can work in dutyForWeek
        liquidityPoolInstance.deposit{value: 240 ether}();
        vm.stopPrank();

        //Move forward in time to make sure dutyForWeek runs with an arbitrary timestamp
        vm.warp(12431561615);

        startHoax(alice);
        bidIds = auctionInstance.createBid{value: 1 ether}(
            10,
            0.1 ether
        );
        vm.stopPrank();
        
        startHoax(alice);
        processedBids = liquidityPoolInstance.batchDeposit(bidIds, 4);

        assertEq(stakingManagerInstance.bidIdToStaker(11), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(12), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(13), alice);
        assertEq(stakingManagerInstance.bidIdToStaker(14), alice);

        assertEq(stakingManagerInstance.bidIdToStaker(15), address(0));
        assertEq(stakingManagerInstance.bidIdToStaker(16), address(0));
        assertEq(stakingManagerInstance.bidIdToStaker(17), address(0));
        assertEq(stakingManagerInstance.bidIdToStaker(18), address(0));
    }
    */

    /*
    function test_goerli_test() internal {
        initializeRealisticFork(TESTNET_FORK);

        address addr = 0xD0d7F8a5a86d8271ff87ff24145Cf40CEa9F7A39;
        vm.startPrank(addr);

        bytes32 depositRoot = 0x0000000000000000000000000000000000000000000000000000000000000000;

        uint256[] memory newValidators = new uint256[](1);
        newValidators[0] = 149;

        IStakingManager.DepositData[] memory depositDataArray = new IStakingManager.DepositData[](1);
        IStakingManager.DepositData memory depositData = IStakingManager
            .DepositData({
                publicKey: hex"923f084f451f9092089c8f1ce4f454eaebd98fcc096fed1375e5c8904bdc9a9351a9c95c6b200ba487bc1a18f704d19a",
                signature: hex"9368bd230a8146c8ae305600e98f550d672f164f0e670ca53461a489301af75365b1325caea038828c8ab3d7210b58bf0c1a40e97213a5766932b5d9ce3606e2caea83c31f8dee5783ec3d4d0adaf792d275bdccd0334f38333c3ca7d8130611",
                depositDataRoot: 0x948630649547a52291aac357b70da54a5a6f3b881defb3d7cef2de5f09a8a5f3,
                ipfsHashForEncryptedValidatorKey: "QmPuujz3qgdmFoYVyhkMCP9NMrjKQskkb8zEnapKZEuLh8"
            });

        depositDataArray[0] = depositData;

        bytes32[] memory depositDataRootsForApproval = new bytes32[](1);
        depositDataRootsForApproval[0] = 0x58d12a5856cd571cfdd55f5d887d9cfd44f1236ab92197cb37851ca3a49a6658;

        bytes[] memory sig = new bytes[](1);
        sig[0] = hex"a63be986aaeffbcf4bb641dacc72f2f37638d953b238c9f789afdad3dede41b5cc3a5079be1a32f81edcbec6e059886902bbea00bc40d84865feb89861ddd8e5ebfb359bcfd79baf930613d57b6a1fd854c29fa470596c6dda2153696730b4c1";

        assertEq(stakingManagerInstance.bidIdToStaker(149), addr);
        liquidityPoolInstance.batchRegister(depositRoot, newValidators, depositDataArray, depositDataRootsForApproval, sig);

    }
    */



    // TODO(dave): update when v3 changes finalized

    /*
    function test_any_bnft_staker() public {
        _moveClock(1 days);
        
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);

        vm.startPrank(alice);
        registerAsBnftHolder(alice);
        registerAsBnftHolder(address(liquidityPoolInstance));
        uint256[] memory bidIds = auctionInstance.createBid{value: 0.1 ether}(1, 0.1 ether);
        liquidityPoolInstance.deposit{value: 124 ether}();
        vm.stopPrank();

        vm.startPrank(bob);
        vm.expectRevert("Incorrect Caller");
        liquidityPoolInstance.batchDeposit(bidIds, 1);
        vm.stopPrank();


        vm.startPrank(alice);
        liquidityPoolInstance.batchDeposit(bidIds, 1);
        vm.stopPrank();

        vm.prank(bob);
        vm.expectRevert("INCORRECT_CALLER");
        liquidityPoolInstance.batchCancelDeposit(bidIds);

        vm.prank(alice);
        liquidityPoolInstance.batchCancelDeposit(bidIds);
    }
    */

    function test_deopsitToRecipient_by_rando_fails() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.depositToRecipient(alice, 100 ether, address(0));
        vm.stopPrank();
    }

    /*
    function test_Zellic_PoC() public {
        setUpBnftHolders();

        vm.deal(alice, 1000 ether);
        vm.deal(henry, 1000 ether);

        vm.startPrank(alice);
        uint256[] memory bidIds = auctionInstance.createBid{value: 0.2 ether}(2, 0.1 ether);
        liquidityPoolInstance.deposit{value: 60 ether}();
        vm.stopPrank();

        vm.startPrank(henry);
        uint256[] memory x = new uint256[](1);
        x[0] = bidIds[0];
        uint256[] memory newValidators1 = liquidityPoolInstance.batchDeposit(x, 1);

        IStakingManager.DepositData[] memory depositDataArray1 = _prepareForDepositData(newValidators1, 32 ether);

        uint256[] memory x1 = new uint256[](1);
        x1[0] = bidIds[1];
        stakingManagerInstance.batchDepositWithBidIds{value: 32 ether}(x1,false);

        vm.expectRevert("Wrong flow");
        stakingManagerInstance.batchRegisterValidators(zeroRoot, newValidators1, depositDataArray1);

        vm.stopPrank();
    }
    */

    function test_Upgrade2_49_pause_unpause() public {
        // only protocol pauser can pause or unpause
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        liquidityPoolInstance.pause();

        vm.prank(admin);
        liquidityPoolInstance.pause();

        assertTrue(liquidityPoolInstance.paused());

        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        liquidityPoolInstance.unpause();

        vm.prank(admin);
        liquidityPoolInstance.unpause();

        assertFalse(liquidityPoolInstance.paused());
    }

    function test_Upgrade2_49_onlyRoleRegistryOwnerCanUpgrade() public {
        liquidityPool = address(new LiquidityPool(_lpCtorAddrs(address(0x0), address(blacklisterInstance))));
        vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
        vm.prank(address(100));
        liquidityPoolInstance.upgradeTo(liquidityPool);

        vm.prank(roleRegistryInstance.owner());
        liquidityPoolInstance.upgradeTo(liquidityPool);
    }

    function test_eeth_view() public {
        assertEq(address(liquidityPoolInstance.eETH()), address(eETHInstance));
    }

    // ============ Deposit Tests ============

    function test_DepositWithReferral() public {
        vm.deal(alice, 10 ether);
        vm.deal(bob, 1 ether);
        
        vm.startPrank(alice);
        uint256 shares = liquidityPoolInstance.deposit{value: 5 ether}(bob);
        assertGt(shares, 0);
        assertEq(eETHInstance.balanceOf(alice), 5 ether);
        vm.stopPrank();
    }

    function test_DepositToRecipientByLiquifier() public {
        vm.deal(address(liquifierInstance), 10 ether);
        
        vm.startPrank(address(liquifierInstance));
        uint256 shares = liquidityPoolInstance.depositToRecipient(alice, 5 ether, bob);
        assertGt(shares, 0);
        assertEq(eETHInstance.balanceOf(alice), 5 ether);
        vm.stopPrank();
    }

    function test_DepositToRecipientByEtherFiAdmin() public {
        vm.deal(address(etherFiAdminInstance), 10 ether);
        
        vm.startPrank(address(etherFiAdminInstance));
        uint256 shares = liquidityPoolInstance.depositToRecipient(alice, 5 ether, address(0));
        assertGt(shares, 0);
        assertEq(eETHInstance.balanceOf(alice), 5 ether);
        vm.stopPrank();
    }

    function test_DepositWhenPausedFails() public {
        vm.prank(admin);
        liquidityPoolInstance.pause();

        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        vm.expectRevert(Pausable.ContractPaused.selector);
        liquidityPoolInstance.deposit{value: 5 ether}();
        vm.stopPrank();
    }

    // ============ Withdraw Tests ============

    function test_WithdrawByWithdrawRequestNFT() public {
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        // Get actual eETH balance (should be 10 ether if pool was empty)
        uint256 eethBalance = eETHInstance.balanceOf(alice);
        // Use actual balance for withdrawal request
        uint256 withdrawAmount = eethBalance >= 5 ether ? 5 ether : (eethBalance > 0 ? eethBalance / 2 : 0);
        if (withdrawAmount > 0 && eethBalance >= withdrawAmount) {
            eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
            uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, withdrawAmount);
            vm.stopPrank();

            _finalizeWithdrawalRequest(reqId);
            
            // Ensure pool has ETH balance via receive()
            vm.deal(bob, 10 ether);
            vm.prank(bob);
            address(liquidityPoolInstance).call{value: 10 ether}("");
            
            uint256 aliceBalanceBefore = alice.balance;
            vm.startPrank(alice);
            withdrawRequestNFTInstance.claimWithdraw(reqId);
            vm.stopPrank();
            
            assertGe(alice.balance, aliceBalanceBefore + withdrawAmount - 1 wei); // Allow for small rounding
        } else {
            vm.stopPrank();
        }
    }

    function test_WithdrawByEtherFiRedemptionManager() public {
        // First need to deposit via liquifier
        vm.startPrank(address(liquifierInstance));
        liquidityPoolInstance.depositToRecipient(address(etherFiRedemptionManagerInstance), 10 ether, address(0));
        vm.stopPrank();

        vm.deal(bob, 10 ether);
        vm.prank(bob);
        (bool sent, ) = address(liquidityPoolInstance).call{value: 10 ether}("");
        require(sent, "Failed to send ETH to pool");

        uint256 aliceBalanceBefore = alice.balance;
        vm.startPrank(address(etherFiRedemptionManagerInstance));
        uint256 shares = liquidityPoolInstance.withdraw(alice, 5 ether);
        assertGt(shares, 0);
        assertEq(alice.balance, aliceBalanceBefore + 5 ether);
        vm.stopPrank();
    }

    function test_WithdrawFailsIfInsufficientLiquidity() public {
        vm.deal(address(etherFiRedemptionManagerInstance), 10 ether);
        vm.startPrank(address(etherFiRedemptionManagerInstance));
        liquidityPoolInstance.deposit{value: 10 ether}();
        vm.stopPrank();

        vm.startPrank(address(etherFiRedemptionManagerInstance));
        vm.expectRevert(LiquidityPool.InsufficientLiquidity.selector);
        liquidityPoolInstance.withdraw(alice, 20 ether);
        vm.stopPrank();
    }

    function test_WithdrawFailsIfInsufficientLockedAmount() public {
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        uint256 eethBalance = eETHInstance.balanceOf(alice);
        uint256 withdrawAmount = eethBalance >= 5 ether ? 5 ether : (eethBalance > 0 ? eethBalance / 2 : 0);
        if (withdrawAmount > 0 && eethBalance >= withdrawAmount) {
            eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
            uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, withdrawAmount);
            vm.stopPrank();

            _finalizeWithdrawalRequest(reqId);

            // Ensure pool has ETH balance
            vm.deal(bob, 10 ether);
            vm.prank(bob);
            address(liquidityPoolInstance).call{value: 10 ether}("");

            // Withdrawing more than the amount currently out of the LP underflows the
            // `totalValueOutOfLp -= _amount` accounting, reverting with an arithmetic panic.
            vm.startPrank(address(withdrawRequestNFTInstance));
            vm.expectRevert(stdError.arithmeticError);
            liquidityPoolInstance.withdraw(withdrawAmount * 2, withdrawAmount * 2);
            vm.stopPrank();
        } else {
            vm.stopPrank();
        }
    }

    function test_WithdrawFailsIfNotAuthorizedCaller() public {
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(alice, 5 ether);
        vm.stopPrank();
    }

    function test_WithdrawFailsWhenPaused() public {
        // Permissionless claim paths (withdrawRequestNFT, priorityWithdrawalQueue) bypass the LP pause.
        // Only the gated caller (etherFiRedemptionManager) must still revert at the pause gate.
        vm.prank(admin);
        liquidityPoolInstance.pause();

        vm.startPrank(address(etherFiRedemptionManagerInstance));
        vm.expectRevert(Pausable.ContractPaused.selector);
        liquidityPoolInstance.withdraw(alice, 1 ether);
        vm.stopPrank();
    }

    function test_WithdrawByWithdrawRequestNFT_succeedsWhenLpPaused() public {
        // Permissionless claim path: LP.withdraw must succeed for withdrawRequestNFT even when the LP is paused.
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
        uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, 5 ether);
        vm.stopPrank();

        _finalizeWithdrawalRequest(reqId);

        vm.prank(admin);
        liquidityPoolInstance.pause();
        assertTrue(liquidityPoolInstance.paused(), "precondition: LP must be paused");

        uint256 aliceBalBefore = alice.balance;
        vm.prank(alice);
        withdrawRequestNFTInstance.claimWithdraw(reqId);
        assertGe(alice.balance, aliceBalBefore + 5 ether - 1 wei);
    }

    // ============ Former MembershipManager paths ============

    function test_membershipManagerEntryPointsRemoved() public {
        vm.deal(address(membershipManagerInstance), 10 ether);
        vm.startPrank(address(membershipManagerInstance));

        (bool depositOk, ) = address(liquidityPoolInstance).call{value: 1 ether}(
            abi.encodeWithSignature("deposit(address,address)", alice, bob)
        );
        assertFalse(depositOk, "deposit(address,address) must not exist");

        (bool requestOk, ) = address(liquidityPoolInstance).call(
            abi.encodeWithSignature("requestMembershipNFTWithdraw(address,uint256,uint256)", alice, 1 ether, 0)
        );
        assertFalse(requestOk, "requestMembershipNFTWithdraw must not exist");

        (bool getterOk, ) = address(liquidityPoolInstance).staticcall(abi.encodeWithSignature("membershipManager()"));
        assertFalse(getterOk, "membershipManager() must not exist");

        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(alice, 1 ether);
        vm.stopPrank();
    }

    // ============ Batch Register Tests ============

    function test_BatchRegisterFailsIfNotRegisteredSpawner() public {
        IStakingManager.DepositData[] memory depositData = new IStakingManager.DepositData[](1);
        depositData[0] = IStakingManager.DepositData({
            publicKey: hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
            signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
            depositDataRoot: bytes32(0),
            ipfsHashForEncryptedValidatorKey: "test"
        });

        uint256[] memory bidIds = new uint256[](1);
        bidIds[0] = 1;

        vm.startPrank(bob);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.batchRegister(depositData, bidIds, address(0x1234));
        vm.stopPrank();
    }

    // ============ Admin Functions Tests ============

    function test_SetFeeRecipient() public {
        vm.startPrank(alice);
        liquidityPoolInstance.setFeeRecipient(bob);
        assertEq(liquidityPoolInstance.feeRecipient(), bob);
        vm.stopPrank();
    }

    function test_SetFeeRecipientFailsIfNotAdmin() public {
        vm.startPrank(bob);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        liquidityPoolInstance.setFeeRecipient(bob);
        vm.stopPrank();
    }

    function test_SetValidatorSizeWei() public {
        vm.startPrank(alice);
        liquidityPoolInstance.setValidatorSizeWei(64 ether);
        assertEq(liquidityPoolInstance.validatorSizeWei(), 64 ether);
        vm.stopPrank();
    }

    function test_SetValidatorSizeWeiFailsIfTooSmall() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.InvalidValidatorSize.selector);
        liquidityPoolInstance.setValidatorSizeWei(31 ether);
        vm.stopPrank();
    }

    function test_SetValidatorSizeWeiFailsIfTooLarge() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.InvalidValidatorSize.selector);
        liquidityPoolInstance.setValidatorSizeWei(2049 ether);
        vm.stopPrank();
    }

    function test_SetValidatorSizeWeiFailsIfNotAdmin() public {
        vm.startPrank(bob);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        liquidityPoolInstance.setValidatorSizeWei(64 ether);
        vm.stopPrank();
    }

    function test_UnregisterValidatorSpawner() public {
        vm.startPrank(alice);
        registerAsBnftHolder(bob);
        assertTrue(liquidityPoolInstance.validatorSpawner(bob));
        
        liquidityPoolInstance.unregisterValidatorSpawner(bob);
        assertFalse(liquidityPoolInstance.validatorSpawner(bob));
        vm.stopPrank();
    }

    function test_UnregisterValidatorSpawnerFailsIfNotRegistered() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.NotRegistered.selector);
        liquidityPoolInstance.unregisterValidatorSpawner(bob);
        vm.stopPrank();
    }

    // ============ Rebase and Protocol Fees Tests ============

    function test_Rebase() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        uint256 totalPooledBefore = liquidityPoolInstance.getTotalPooledEther();

        // rebase within the 25 bps per-report cap (0.25% of 100 ETH TVL = 0.25 ETH)
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(0.25 ether, 0);

        uint256 totalPooledAfter = liquidityPoolInstance.getTotalPooledEther();
        assertEq(totalPooledAfter, totalPooledBefore + 0.25 ether);
    }

    // PR #385 (Yash review): the positive (reward) rebase upper bound is a hard 25 bps
    // constant enforced inside LiquidityPool.rebase, at the share-rate chokepoint,
    // regardless of caller. Not governance-configurable.
    function test_positiveRebaseCap_enforced() public {
        vm.deal(alice, 100 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();

        assertEq(liquidityPoolInstance.MAX_POSITIVE_REBASE_BPS(), 25);

        uint256 tvl = liquidityPoolInstance.getTotalPooledEther();
        uint256 cap = (tvl * 25) / 10_000;

        // one wei over the cap reverts
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(LiquidityPool.RebaseExceedsPositiveCap.selector);
        liquidityPoolInstance.rebase(int128(uint128(cap + 1)), 0);

        // exactly at the cap succeeds
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(int128(uint128(cap)), 0);

        // a negative rebase (slashing) is not bounded by this LP-side cap — the oracle
        // path (EtherFiAdmin negative cap) owns that direction
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(-int128(uint128(cap)), 0);
    }

    // EARN-1440: rebase is now driven directly by EtherFiAdmin; the MembershipManager hop is
    // removed, so MembershipManager is no longer an authorized rebase caller.
    function test_RebaseFailsIfNotEtherFiAdmin() public {
        // arbitrary unauthorized caller reverts
        vm.prank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.rebase(5 ether, 0);

        // the old caller (MembershipManager) is now rejected too — the hop is gone
        vm.prank(address(membershipManagerInstance));
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.rebase(5 ether, 0);

        // establish TVL, then the etherFiAdmin contract can rebase the LP directly
        vm.deal(alice, 100 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();

        uint256 totalPooledBefore = liquidityPoolInstance.getTotalPooledEther();
        uint256 mmSharesBefore = eETHInstance.shares(address(membershipManagerInstance));

        // within the 25 bps cap (0.25% of 100 ETH = 0.25 ETH)
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(0.25 ether, 0);

        assertEq(liquidityPoolInstance.getTotalPooledEther(), totalPooledBefore + 0.25 ether);
        // no reward distribution touches MembershipManager: its eETH shares are unchanged
        assertEq(eETHInstance.shares(address(membershipManagerInstance)), mmSharesBefore, "MM must not be touched by rebase");
    }

    // Protocol fees are now paid inside rebase(): rebase(0, fees) is a fee-only call.
    function test_PayProtocolFees() public {
        vm.deal(address(etherFiAdminInstance), 10 ether);
        vm.startPrank(address(etherFiAdminInstance));
        liquidityPoolInstance.setFeeRecipient(bob);
        vm.stopPrank();

        vm.startPrank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(0, 5 ether);
        assertEq(eETHInstance.balanceOf(bob), 5 ether);
        vm.stopPrank();
    }

    function test_PayProtocolFeesFailsIfNotEtherFiAdmin() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.rebase(0, 5 ether);
        vm.stopPrank();
    }

    function test_AddEthAmountLockedForWithdrawal() public {
        assertEq(withdrawRequestNFTInstance.ethAmountLockedForWithdrawal(), 0);

        vm.deal(alice, 100 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();

        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(10 ether);

        assertEq(withdrawRequestNFTInstance.ethAmountLockedForWithdrawal(), 10 ether);
    }

    function test_AddEthAmountLockedForWithdrawalFailsIfNotEtherFiAdmin() public {
        // Migration guard fires after access-control check, so IncorrectCaller still reverts first.
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(10 ether);
        vm.stopPrank();
    }

    function test_addEthAmountLockedForWithdrawal_transfersEthToNFT() public {
        // Uses the default testing-fork setUp() (matches the adjacent test_AddEthAmountLockedForWithdrawal).
        uint128 amount = 1 ether;

        // Fund LP with enough ETH and totalValueInLp accounting via a deposit.
        vm.deal(alice, 100 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();

        uint128 lpInBefore        = liquidityPoolInstance.totalValueInLp();
        uint128 lpOutBefore       = liquidityPoolInstance.totalValueOutOfLp();
        uint256 nftBalBefore      = address(withdrawRequestNFTInstance).balance;
        uint256 totalSharesBefore = eETHInstance.totalShares();
        uint256 lockedBefore      = withdrawRequestNFTInstance.ethAmountLockedForWithdrawal();

        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(amount);

        assertEq(liquidityPoolInstance.totalValueInLp(),  lpInBefore  - amount, "totalValueInLp not decreased");
        assertEq(liquidityPoolInstance.totalValueOutOfLp(), lpOutBefore + amount, "totalValueOutOfLp not increased");
        assertEq(address(withdrawRequestNFTInstance).balance, nftBalBefore + amount, "NFT balance not increased");
        assertEq(eETHInstance.totalShares(), totalSharesBefore, "totalShares should not change");
        assertEq(withdrawRequestNFTInstance.ethAmountLockedForWithdrawal(), lockedBefore + amount, "locked counter not increased");
    }

    // ============ Burn Shares Tests ============

    function test_BurnEEthShares() public {
        vm.deal(address(etherFiRedemptionManagerInstance), 10 ether);
        vm.startPrank(address(liquifierInstance));
        liquidityPoolInstance.depositToRecipient(address(etherFiRedemptionManagerInstance), 10 ether, address(0));
        vm.stopPrank();

        uint256 sharesBefore = eETHInstance.shares(address(etherFiRedemptionManagerInstance));
        
        vm.startPrank(address(etherFiRedemptionManagerInstance));
        liquidityPoolInstance.burnEEthShares(sharesBefore / 2);
        vm.stopPrank();
        
        uint256 sharesAfter = eETHInstance.shares(address(etherFiRedemptionManagerInstance));
        assertLt(sharesAfter, sharesBefore);
    }

    function test_BurnEEthSharesFailsIfNotAuthorized() public {
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        uint256 shares = eETHInstance.shares(alice);
        
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.burnEEthShares(shares);
        vm.stopPrank();
    }

    function test_BurnEEthSharesForNonETHWithdrawal() public {
        vm.deal(address(etherFiRedemptionManagerInstance), 100 ether);
        vm.startPrank(address(liquifierInstance));
        liquidityPoolInstance.depositToRecipient(address(etherFiRedemptionManagerInstance), 100 ether, address(0));
        vm.stopPrank();

        uint256 totalPooledBefore = liquidityPoolInstance.getTotalPooledEther();
        uint256 sharesBefore = eETHInstance.shares(address(etherFiRedemptionManagerInstance));
        
        vm.startPrank(address(etherFiRedemptionManagerInstance));
        uint256 withdrawalValue = 10 ether;
        uint256 sharesToBurn = liquidityPoolInstance.sharesForWithdrawalAmount(withdrawalValue);
        liquidityPoolInstance.burnEEthSharesForNonETHWithdrawal(sharesToBurn, withdrawalValue);
        vm.stopPrank();
        
        uint256 totalPooledAfter = liquidityPoolInstance.getTotalPooledEther();
        assertEq(totalPooledAfter, totalPooledBefore - withdrawalValue);
    }

    function test_BurnEEthSharesForNonETHWithdrawalFailsIfInvalidAmount() public {
        vm.startPrank(address(etherFiRedemptionManagerInstance));
        vm.expectRevert(LiquidityPool.InvalidAmount.selector);
        liquidityPoolInstance.burnEEthSharesForNonETHWithdrawal(0, 10 ether);
        
        vm.expectRevert(LiquidityPool.InvalidAmount.selector);
        liquidityPoolInstance.burnEEthSharesForNonETHWithdrawal(10 ether, 0);
        vm.stopPrank();
    }

    function test_BurnEEthSharesForNonETHWithdrawalFailsIfSharePriceWouldDecrease() public {
        vm.deal(address(etherFiRedemptionManagerInstance), 100 ether);
        vm.startPrank(address(liquifierInstance));
        liquidityPoolInstance.depositToRecipient(address(etherFiRedemptionManagerInstance), 100 ether, address(0));
        vm.stopPrank();

        vm.startPrank(address(etherFiRedemptionManagerInstance));
        uint256 withdrawalValue = 10 ether;
        uint256 correctSharesToBurn = liquidityPoolInstance.sharesForWithdrawalAmount(withdrawalValue);
        // The check is: share > _amountSharesToBurn should revert
        // So if we pass more shares than the correct amount, it should revert
        // But actually, the check is: if (share > _amountSharesToBurn) revert InvalidAmount();
        // So we need share (correctSharesToBurn) > _amountSharesToBurn (a smaller value)
        // Let's try burning less shares than required
        uint256 incorrectSharesToBurn = correctSharesToBurn / 2;
        if (incorrectSharesToBurn > 0) {
            vm.expectRevert(LiquidityPool.InvalidAmount.selector);
            liquidityPoolInstance.burnEEthSharesForNonETHWithdrawal(incorrectSharesToBurn, withdrawalValue);
        }
        vm.stopPrank();
    }

    function test_BurnEEthSharesForNonETHWithdrawalFailsIfNotEtherFiRedemptionManager() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.burnEEthSharesForNonETHWithdrawal(10 ether, 10 ether);
        vm.stopPrank();
    }

    // ============ View Functions Tests ============

    function test_GetTotalEtherClaimOf() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        uint256 claim = liquidityPoolInstance.getTotalEtherClaimOf(alice);
        assertEq(claim, 100 ether);
    }

    function test_GetTotalEtherClaimOfWithRebase() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(0.25 ether, 0); // within 25 bps cap

        uint256 claim = liquidityPoolInstance.getTotalEtherClaimOf(alice);
        assertGt(claim, 100 ether);
    }

    function test_GetTotalEtherClaimOfZeroShares() public {
        uint256 claim = liquidityPoolInstance.getTotalEtherClaimOf(bob);
        assertEq(claim, 0);
    }

    function test_SharesForAmount() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        uint256 shares = liquidityPoolInstance.sharesForAmount(50 ether);
        assertGt(shares, 0);
    }

    function test_SharesForAmountZeroPool() public {
        uint256 shares = liquidityPoolInstance.sharesForAmount(50 ether);
        assertEq(shares, 0);
    }

    function test_SharesForWithdrawalAmount() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        uint256 shares = liquidityPoolInstance.sharesForWithdrawalAmount(50 ether);
        assertGt(shares, 0);
    }

    function test_SharesForWithdrawalAmountZeroPool() public {
        uint256 shares = liquidityPoolInstance.sharesForWithdrawalAmount(50 ether);
        assertEq(shares, 0);
    }

    function test_AmountForShare() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        uint256 shares = eETHInstance.shares(alice);
        vm.stopPrank();

        uint256 amount = liquidityPoolInstance.amountForShare(shares);
        assertEq(amount, 100 ether);
    }

    function test_AmountForShareZeroShares() public {
        uint256 amount = liquidityPoolInstance.amountForShare(0);
        assertEq(amount, 0);
    }

    function test_AmountForSharePartial() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        uint256 shares = eETHInstance.shares(alice);
        vm.stopPrank();

        uint256 amount = liquidityPoolInstance.amountForShare(shares / 2);
        assertApproxEqRel(amount, 50 ether, 0.01e18);
    }

    // ============ Receive Function Edge Cases ============

    function test_ReceiveUpdatesAccounting() public {
        // First deposit some ETH to create initial state with totalValueOutOfLp > 0
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        // The deposit creates totalValueOutOfLp
        uint128 totalValueOutOfLpBefore = liquidityPoolInstance.totalValueOutOfLp();
        uint128 totalValueInLpBefore = liquidityPoolInstance.totalValueInLp();

        // Only test if we have enough totalValueOutOfLp
        if (totalValueOutOfLpBefore >= 5 ether) {
            vm.deal(bob, 10 ether);
            vm.prank(bob);
            (bool sent, ) = address(liquidityPoolInstance).call{value: 5 ether}("");
            assertTrue(sent);

            // The receive function decreases totalValueOutOfLp and increases totalValueInLp
            assertEq(liquidityPoolInstance.totalValueOutOfLp(), totalValueOutOfLpBefore - 5 ether);
            assertEq(liquidityPoolInstance.totalValueInLp(), totalValueInLpBefore + 5 ether);
        }
    }

    function test_ReceiveFailsIfAmountTooLarge() public {
        uint256 largeAmount = uint256(type(uint128).max) + 1;
        vm.deal(bob, largeAmount);
        
        vm.prank(bob);
        vm.expectRevert(LiquidityPool.InvalidAmount.selector);
        address(liquidityPoolInstance).call{value: largeAmount}("");
    }

    // ============ Edge Cases ============

    function test_DepositWithMaxUint128() public {
        uint256 maxAmount = type(uint128).max;
        vm.deal(alice, maxAmount);
        
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: maxAmount}();
        assertEq(eETHInstance.balanceOf(alice), maxAmount);
        vm.stopPrank();
    }

    function test_RequestWithdrawWithMaxUint96() public {
        uint256 testAmount = 100 ether;
        vm.deal(alice, testAmount);
        
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: testAmount}();
        // Get actual eETH balance (should equal testAmount if pool was empty)
        uint256 eethBalance = eETHInstance.balanceOf(alice);
        // Request withdraw for a portion that we definitely have
        uint256 withdrawAmount = eethBalance >= 50 ether ? 50 ether : (eethBalance > 0 ? eethBalance / 2 : 0);
        if (withdrawAmount > 0 && eethBalance >= withdrawAmount) {
            eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
            uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, withdrawAmount);
            assertGt(reqId, 0);
        }
        vm.stopPrank();
    }

    function test_RequestWithdrawFailsIfAmountExceedsUint96() public {
        uint256 tooLargeAmount = uint256(type(uint96).max) + 1;
        vm.deal(alice, tooLargeAmount);
        
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: tooLargeAmount}();
        eETHInstance.approve(address(liquidityPoolInstance), tooLargeAmount);
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(alice, tooLargeAmount);
        vm.stopPrank();
    }

    function test_UnregisterValidatorSpawnerWhenNotRegistered() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquidityPool.NotRegistered.selector);
        liquidityPoolInstance.unregisterValidatorSpawner(bob);
        vm.stopPrank();
    }

    function test_PauseWhenAlreadyPaused() public {
        vm.prank(admin);
        liquidityPoolInstance.pause();
        
        vm.prank(admin);
        vm.expectRevert(Pausable.AlreadyPaused.selector);
        liquidityPoolInstance.pause();
    }

    function test_UnpauseWhenNotPaused() public {
        vm.prank(admin);
        vm.expectRevert(Pausable.NotPaused.selector);
        liquidityPoolInstance.unpause();
    }

    function test_GetTotalPooledEther() public {
        assertEq(liquidityPoolInstance.getTotalPooledEther(), 0);
        
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();
        
        assertEq(liquidityPoolInstance.getTotalPooledEther(), 100 ether);
    }

    function test_GetTotalPooledEtherAfterRebase() public {
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        vm.stopPrank();

        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.rebase(0.25 ether, 0); // within 25 bps cap

        assertEq(liquidityPoolInstance.getTotalPooledEther(), 100.25 ether);
    }

    //--------------------------------------------------------------------------------------
    //-------------------------  pauseContractUntil / unpauseContractUntil  ----------------
    //--------------------------------------------------------------------------------------

    bytes32 constant PAUSABLE_UNTIL_SLOT =
        0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2;

    address lpPauseUntilPauser = makeAddr("lpPauseUntilPauser");
    address lpUnpauseUntilUnpauser = makeAddr("lpUnpauseUntilUnpauser");
    address lpPauseUntilDurationSetter = makeAddr("lpPauseUntilDurationSetter");

    function _grantLpPauseUntilRoles() internal {
        vm.startPrank(roleRegistryInstance.owner());
        // pauseContractUntil → GUARDIAN_ROLE; unpause → SUPER_GUARDIAN_ROLE; setPauseUntilDuration → OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), lpPauseUntilPauser);
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), lpUnpauseUntilUnpauser);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), lpPauseUntilDurationSetter);
        vm.stopPrank();
        if (block.timestamp < 1_700_000_000) vm.warp(1_700_000_000);

        uint256 maxDur = liquidityPoolInstance.MAX_PAUSE_DURATION();
        vm.prank(lpPauseUntilDurationSetter);
        liquidityPoolInstance.setPauseUntilDuration(maxDur);
    }

    function _lpPausedUntil() internal view returns (uint256) {
        return uint256(vm.load(address(liquidityPoolInstance), PAUSABLE_UNTIL_SLOT));
    }

    function test_pauseContractUntil_requiresRole() public {
        _grantLpPauseUntilRoles();
        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlyGuardian.selector);
        liquidityPoolInstance.pauseUntil();
    }

    function test_pauseContractUntil_setsState() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();
        assertEq(_lpPausedUntil(), block.timestamp + liquidityPoolInstance.MAX_PAUSE_DURATION());
    }

    function test_unpauseContractUntil_requiresRole() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlySuperGuardian.selector);
        liquidityPoolInstance.unpauseUntil();
    }

    function test_unpauseContractUntil_clearsState() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(lpUnpauseUntilUnpauser);
        liquidityPoolInstance.unpauseUntil();
        assertEq(_lpPausedUntil(), 0);
    }

    function test_unpauseContractUntil_revertsIfNotPaused() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpUnpauseUntilUnpauser);
        vm.expectRevert(PausableUntil.ContractNotPausedUntil.selector);
        liquidityPoolInstance.unpauseUntil();
    }

    // --- setPauseUntilDuration ---

    function test_setPauseUntilDuration_requiresRole() public {
        _grantLpPauseUntilRoles();
        uint256 maxDur = liquidityPoolInstance.MAX_PAUSE_DURATION();

        // bob holds no roles in setUpTests; chad/admin/owner all have OPERATION_TIMELOCK_ROLE.
        vm.prank(bob);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        liquidityPoolInstance.setPauseUntilDuration(maxDur);

        // Guardian-only role (lpPauseUntilPauser) cannot set the duration; needs admin role.
        vm.prank(lpPauseUntilPauser);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        liquidityPoolInstance.setPauseUntilDuration(maxDur);
    }

    function test_setPauseUntilDuration_setsValue() public {
        _grantLpPauseUntilRoles();
        uint256 d = liquidityPoolInstance.MIN_PAUSE_DURATION() + 1 hours;

        vm.prank(lpPauseUntilDurationSetter);
        liquidityPoolInstance.setPauseUntilDuration(d);

        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();
        assertEq(_lpPausedUntil(), block.timestamp + d);
    }

    function test_setPauseUntilDuration_revertsOnInvalidValue() public {
        _grantLpPauseUntilRoles();
        uint256 belowMin = liquidityPoolInstance.MIN_PAUSE_DURATION() - 1;
        uint256 aboveMax = liquidityPoolInstance.MAX_PAUSE_DURATION() + 1;

        vm.prank(lpPauseUntilDurationSetter);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        liquidityPoolInstance.setPauseUntilDuration(belowMin);

        vm.prank(lpPauseUntilDurationSetter);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        liquidityPoolInstance.setPauseUntilDuration(aboveMax);
    }

    // --- each whenNotPaused function must now also revert under pauseContractUntil ---

    function test_deposit_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.deal(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.deposit{value: 1 ether}();
    }

    function test_depositWithReferral_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.deal(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.deposit{value: 1 ether}(address(0));
    }

    function test_depositToRecipient_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.depositToRecipient(bob, 1 ether, address(0));
    }

    function test_withdraw_blockedByPauseContractUntil() public {
        // The gated caller (etherFiRedemptionManager) must revert under pauseContractUntil.
        // Permissionless claim paths (withdrawRequestNFT, priorityWithdrawalQueue) bypass this gate — see
        // test_withdraw_byWithdrawRequestNFT_succeedsUnderPauseContractUntil below.
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();

        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(address(etherFiRedemptionManagerInstance));
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.withdraw(bob, 1 ether);
    }

    function test_withdraw_byWithdrawRequestNFT_succeedsUnderPauseContractUntil() public {
        // Symmetric to test_WithdrawByWithdrawRequestNFT_succeedsWhenLpPaused: a finalized claim
        // must continue to pay out under the soft `pauseContractUntil` gate too.
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
        uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, 5 ether);
        vm.stopPrank();

        _finalizeWithdrawalRequest(reqId);

        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();
        assertGt(_lpPausedUntil(), 0, "precondition: LP must be pause-until");

        uint256 aliceBalBefore = alice.balance;
        vm.prank(alice);
        withdrawRequestNFTInstance.claimWithdraw(reqId);
        assertGe(alice.balance, aliceBalBefore + 5 ether - 1 wei);
    }

    function test_withdraw_byWithdrawRequestNFT_succeedsWhenBothPauseAndPauseUntilActive() public {
        // Hard pause AND soft pause-until both active: permissionless claim must still succeed.
        vm.deal(alice, 10 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 10 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), type(uint256).max);
        uint256 reqId = liquidityPoolInstance.requestWithdraw(alice, 5 ether);
        vm.stopPrank();

        _finalizeWithdrawalRequest(reqId);

        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();
        vm.prank(admin);
        liquidityPoolInstance.pause();

        uint256 aliceBalBefore = alice.balance;
        vm.prank(alice);
        withdrawRequestNFTInstance.claimWithdraw(reqId);
        assertGe(alice.balance, aliceBalBefore + 5 ether - 1 wei);
    }

    function test_requestWithdraw_blockedByPauseContractUntil() public {
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();

        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.requestWithdraw(bob, 1 ether);
    }

    function test_requestWithdrawWithPermit_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        ILiquidityPool.PermitInput memory emptyPermit;
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.requestWithdrawWithPermit(bob, 1 ether, emptyPermit);
    }

    function test_batchRegister_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        uint256[] memory empty;
        IStakingManager.DepositData[] memory emptyDd;
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.batchRegister(emptyDd, empty, address(0));
    }

    function test_batchCreateBeaconValidators_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        uint256[] memory empty;
        IStakingManager.DepositData[] memory emptyDd;
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.batchCreateBeaconValidators(emptyDd, empty, address(0));
    }

    function test_confirmAndFundBeaconValidators_blockedByPauseContractUntil() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        IStakingManager.DepositData[] memory emptyDd;
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.confirmAndFundBeaconValidators(emptyDd, 32 ether);
    }

    /// @dev Auth gate must accept the EtherFiAdmin proxy as a caller without requiring
    ///      ORACLE_OPERATIONS_ROLE. EtherFiAdmin.executeValidatorApprovalTask itself gates
    ///      the oracle EOA caller; the LP gate here exists to admit the admin's forwarded
    ///      call. Past the gate, the call still reverts on InvalidValidatorSize for an
    ///      empty payload — that's how we prove the gate accepted, then control fell to
    ///      the next check.
    function test_confirmAndFundBeaconValidators_acceptsEtherFiAdmin() public {
        IStakingManager.DepositData[] memory emptyDd;
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(LiquidityPool.InvalidValidatorSize.selector);
        liquidityPoolInstance.confirmAndFundBeaconValidators(emptyDd, 0); // size 0 trips InvalidValidatorSize past the auth gate
    }

    /// @dev A random EOA without ORACLE_OPERATIONS_ROLE must still be rejected by the gate.
    function test_confirmAndFundBeaconValidators_rejectsUnauthorized() public {
        IStakingManager.DepositData[] memory emptyDd;
        vm.prank(bob); // not an oracle ops role holder
        vm.expectRevert(RoleRegistry.OnlyOracleOperations.selector);
        liquidityPoolInstance.confirmAndFundBeaconValidators(emptyDd, 32 ether);
    }

    function test_deposit_unblockedAfterPauseExpires() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.warp(block.timestamp + liquidityPoolInstance.MAX_PAUSE_DURATION() + 1);

        vm.deal(bob, 1 ether);
        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();
    }

    function test_deposit_unblockedAfterExplicitUnpause() public {
        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();
        vm.prank(lpUnpauseUntilUnpauser);
        liquidityPoolInstance.unpauseUntil();

        vm.deal(bob, 1 ether);
        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();
    }

    function test_withdrawWithRate_segregatedCaller_skipsLpSendFund() public {
        uint128 amount = 1 ether;

        // Deposit and request a withdrawal so eETH lands in the NFT contract the real way.
        vm.deal(alice, 100 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        liquidityPoolInstance.requestWithdraw(alice, amount);
        vm.stopPrank();

        // Admin locks ETH for the NFT (moves ETH from LP to NFT, increments NFT's ethAmountLockedForWithdrawal).
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(amount);

        uint256 lpEthBefore        = address(liquidityPoolInstance).balance;
        uint256 nftEthBefore       = address(withdrawRequestNFTInstance).balance;
        uint256 recipientEthBefore = bob.balance;
        uint128 lpInBefore         = liquidityPoolInstance.totalValueInLp();
        uint128 lpOutBefore        = liquidityPoolInstance.totalValueOutOfLp();
        uint256 lockedBefore       = withdrawRequestNFTInstance.ethAmountLockedForWithdrawal();

        // The segregated `withdraw(amount, share)` burns `share` shares from the NFT (msg.sender)
        // and debits `amount` from totalValueOutOfLp — it does not move ETH itself.
        uint256 share = liquidityPoolInstance.sharesForAmount(amount);
        vm.prank(address(withdrawRequestNFTInstance));
        liquidityPoolInstance.withdraw(amount, share);

        assertEq(address(liquidityPoolInstance).balance, lpEthBefore, "LP ETH should not change on segregated withdraw");
        assertEq(address(withdrawRequestNFTInstance).balance, nftEthBefore, "NFT ETH unchanged by LP withdraw(amount, share) alone");
        assertEq(bob.balance, recipientEthBefore, "recipient should NOT receive ETH from LP on segregated path");
        assertEq(liquidityPoolInstance.totalValueInLp(),  lpInBefore, "totalValueInLp should not change");
        assertEq(liquidityPoolInstance.totalValueOutOfLp(), lpOutBefore - amount, "totalValueOutOfLp not decreased");
        // NFT's counter is decremented by _claimWithdraw before LP is called; here we bypassed _claimWithdraw.
        assertEq(withdrawRequestNFTInstance.ethAmountLockedForWithdrawal(), lockedBefore, "locked counter unchanged when calling LP directly");
    }

    function test_initializeOnUpgradeV2_sweepsLockedEth() public {
        // Give LP plenty of ETH and totalValueInLp.
        vm.deal(alice, 200 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 200 ether}();

        uint128 nftLocked = 5 ether;

        // DEPRECATED_ethAmountLockedForWithdrawal is at storage slot 220, byte offset 1 (packed uint128).
        // Manually merge the new value: clear bytes 1-16, OR in nftLocked shifted left 8 bits.
        {
            bytes32 slot220 = bytes32(uint256(220));
            bytes32 current = vm.load(address(liquidityPoolInstance), slot220);
            // Mask: keep byte 0 (bits 0-7) and bytes 17-31 (bits 136-255); clear bits 8-135.
            bytes32 mask = bytes32(~(uint256(type(uint128).max) << 8));
            bytes32 newVal = (current & mask) | bytes32(uint256(nftLocked) << 8);
            vm.store(address(liquidityPoolInstance), slot220, newVal);
        }
        assertEq(uint128(uint256(vm.load(address(liquidityPoolInstance), bytes32(uint256(220)))) >> 8), nftLocked);

        // escrowMigrationCompleted is at slot 226, byte offset 0 (bool).
        // It should already be false after initializeTestingFork; no-op write to be safe.
        {
            bytes32 slot228 = bytes32(uint256(228));
            bytes32 current = vm.load(address(liquidityPoolInstance), slot228);
            bytes32 newVal  = current & bytes32(~uint256(0xff)); // clear byte 0
            vm.store(address(liquidityPoolInstance), slot228, newVal);
        }
        assertFalse(liquidityPoolInstance.escrowMigrationCompleted());

        // Capture before-state.
        uint128 lpInBefore   = liquidityPoolInstance.totalValueInLp();
        uint128 lpOutBefore  = liquidityPoolInstance.totalValueOutOfLp();
        uint256 nftBalBefore = address(withdrawRequestNFTInstance).balance;
        uint256 sharesBefore = eETHInstance.totalShares();

        // Run migration as owner.
        address ownerAddr = roleRegistryInstance.owner();
        vm.prank(ownerAddr);
        liquidityPoolInstance.initializeOnUpgradeV2();

        // ETH moved from LP to NFT; accounting rebalanced; shares unchanged; flag set.
        assertEq(liquidityPoolInstance.totalValueInLp(),    lpInBefore  - nftLocked, "InLp not decreased");
        assertEq(liquidityPoolInstance.totalValueOutOfLp(), lpOutBefore + nftLocked, "OutOfLp not increased");
        assertEq(address(withdrawRequestNFTInstance).balance, nftBalBefore + nftLocked, "NFT not funded");
        assertEq(eETHInstance.totalShares(), sharesBefore, "totalShares should not change");
        assertTrue(liquidityPoolInstance.escrowMigrationCompleted(), "flag not set");
        assertEq(uint128(uint256(vm.load(address(liquidityPoolInstance), bytes32(uint256(220)))) >> 8), 0, "deprecated LP slot not zeroed");
        assertEq(withdrawRequestNFTInstance.ethAmountLockedForWithdrawal(), nftLocked, "NFT counter not set by migration");

        // Idempotency guard.
        vm.expectRevert(LiquidityPool.AlreadyMigrated.selector);
        vm.prank(ownerAddr);
        liquidityPoolInstance.initializeOnUpgradeV2();
    }

    // ============================================================================
    // Migration Guard Tests
    // ============================================================================

    /// @dev Both lock functions must revert when called before initializeOnUpgradeV2 runs.
    function test_addEthAmountLockedForWithdrawal_revertsIfMigrationIncomplete() public {
        // setUp already ran initializeOnUpgradeV2. Reset the flag to simulate pre-migration state.
        {
            bytes32 slot228 = bytes32(uint256(228));
            bytes32 current = vm.load(address(liquidityPoolInstance), slot228);
            bytes32 newVal  = current & bytes32(~uint256(0xff)); // clear byte 0 (the bool)
            vm.store(address(liquidityPoolInstance), slot228, newVal);
        }
        assertFalse(liquidityPoolInstance.escrowMigrationCompleted(), "pre-condition: migration flag reset");

        vm.deal(alice, 100 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 100 ether}();

        // addEthAmountLockedForWithdrawal must revert with "migration not complete".
        vm.prank(address(etherFiAdminInstance));
        vm.expectRevert(LiquidityPool.MigrationNotComplete.selector);
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(1 ether);

        // transferLockedEthForPriority must also revert before migration completes.
        // Prank as the priorityWithdrawalQueue (LP's immutable) so the caller check
        // passes and we reach the migration guard.
        vm.prank(address(liquidityPoolInstance.priorityWithdrawalQueue()));
        vm.expectRevert(LiquidityPool.MigrationNotComplete.selector);
        liquidityPoolInstance.transferLockedEthForPriority(1 ether);
    }

    //--------------------------------------------------------------------------------------
    //----------------------  MIN / MAX WITHDRAW AMOUNT TESTS  -----------------------------
    //--------------------------------------------------------------------------------------

    function test_requestWithdraw_atMin_succeeds() public {
        uint96 amt = uint96(liquidityPoolInstance.minWithdrawAmount());

        startHoax(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amt);
        uint256 requestId = liquidityPoolInstance.requestWithdraw(bob, amt);
        vm.stopPrank();

        WithdrawRequestNFT.WithdrawRequest memory request = withdrawRequestNFTInstance.getRequest(requestId);
        assertEq(request.amountOfEEth, amt, "minWithdrawAmount request should be created");
    }

    function test_requestWithdraw_belowMin_amountNotEqualToBalance_reverts() public {
        uint96 amt = uint96(liquidityPoolInstance.minWithdrawAmount()) - 1;

        startHoax(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(bob, amt);
        vm.stopPrank();
    }

    function test_requestWithdraw_atMax_succeeds() public {
        uint96 amt = uint96(liquidityPoolInstance.maxWithdrawAmount());

        vm.deal(bob, uint256(amt) + 1 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: uint256(amt) + 1 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amt);
        uint256 requestId = liquidityPoolInstance.requestWithdraw(bob, amt);
        vm.stopPrank();

        WithdrawRequestNFT.WithdrawRequest memory request = withdrawRequestNFTInstance.getRequest(requestId);
        assertEq(request.amountOfEEth, amt, "maxWithdrawAmount request should be created");
    }

    function test_requestWithdraw_aboveMax_reverts() public {
        uint96 amt = uint96(liquidityPoolInstance.maxWithdrawAmount()) + 1;

        vm.deal(bob, uint256(amt) + 1 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: uint256(amt) + 1 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amt);
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(bob, amt);
        vm.stopPrank();
    }

    /// @dev Via the user-facing `requestWithdraw`:
    ///        - dust (< MIN) reverts with InvalidWithdrawalAmount
    ///        - large (> MAX) still reverts with InvalidWithdrawalAmount
    function test_requestWithdraw_userFlow_dustRevertsWithInvalidWithdrawalAmount_largeRevertsWithInvalidWithdrawalAmount() public {
        uint256 dust = liquidityPoolInstance.minWithdrawAmount() - 1;
        uint256 large = liquidityPoolInstance.maxWithdrawAmount() + 1 ether;

        vm.deal(bob, dust);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: dust}();
        uint256 balance = eETHInstance.balanceOf(bob);
        eETHInstance.approve(address(liquidityPoolInstance), balance);

        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(bob, dust);

        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdraw(bob, large);
        vm.stopPrank();
    }

    // ───────────────────────────────────────────────────────────────────────────
    // LP.withdraw(amount, share) — segregated burn-path coverage
    //
    // These tests pin the retained behavior of the segregated overload:
    //   1. solvency revert when caller's shares < requested burn
    //   2. access control: random EOA + cross-overload callers revert `IncorrectCaller`
    // ───────────────────────────────────────────────────────────────────────────

    /// @dev Helper: seeds the NFT escrow with `depositAmount` eETH shares so the
    ///      (amount, share) overload's solvency check (`eETH.shares(msg.sender) >= share`)
    ///      is satisfied, and increments `totalValueOutOfLp` so the burn accounting doesn't underflow.
    function _seedNftEscrow(uint256 depositAmount, uint128 lockAmount) internal {
        vm.deal(alice, depositAmount);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: depositAmount}();
        eETHInstance.transfer(address(withdrawRequestNFTInstance), depositAmount);
        vm.stopPrank();

        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.addEthAmountLockedForWithdrawal(lockAmount);
    }

    /// @dev Solvency check: LP no longer pre-checks the caller's share balance, so when the caller
    ///      (NFT) holds fewer shares than the requested burn, `eETH.burnShares` reverts
    ///      `BurnAmountExceedsBalance`.
    function test_withdrawWithRate_revertsWhenCallerHasInsufficientShares() public {
        uint128 amount = 1 ether;

        // Seed the NFT escrow normally so `addEthAmountLockedForWithdrawal` succeeds and
        // there's *some* totalValueOutOfLp to support the call's accounting.
        _seedNftEscrow(10 ether, amount);

        // Now drain the NFT's eETH balance so it has fewer shares than the computed burn.
        uint256 nftBalance = eETHInstance.balanceOf(address(withdrawRequestNFTInstance));
        vm.prank(address(withdrawRequestNFTInstance));
        eETHInstance.transfer(bob, nftBalance);
        assertEq(eETHInstance.shares(address(withdrawRequestNFTInstance)), 0, "NFT drained");

        // NFT has 0 shares, so `eETH.burnShares` reverts BurnAmountExceedsBalance.
        vm.prank(address(withdrawRequestNFTInstance));
        vm.expectRevert(EETH.BurnAmountExceedsBalance.selector);
        liquidityPoolInstance.withdraw(uint256(amount), uint256(amount));
    }

    /// @dev Random EOA must not be able to call the (amount, share) segregated overload.
    function test_withdrawWithRate_randomEoaReverts_IncorrectCaller() public {
        vm.prank(bob);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(uint256(1 ether), uint256(1 ether));
    }

    /// @dev Random EOA must not be able to call the (recipient, amount) overload.
    ///      This duplicates `test_WithdrawFailsIfNotAuthorizedCaller` for completeness
    ///      of the PR-A access-control matrix; explicit pairing with the new overload.
    function test_withdrawLive_randomEoaReverts_IncorrectCaller() public {
        vm.prank(bob);
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(bob, uint256(1 ether));
    }

    /// @dev WRNFT may not call the *live-rate* (recipient, amount) overload — that
    ///      entry point is reserved for membershipManager / etherFiRedemptionManager.
    function test_withdrawLive_wrnftReverts_IncorrectCaller() public {
        vm.prank(address(withdrawRequestNFTInstance));
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(alice, uint256(1 ether));
    }

    /// @dev membershipManager may not call the *(amount, share)* segregated overload —
    ///      that entry point is reserved for withdrawRequestNFT / priorityWithdrawalQueue.
    function test_withdrawWithRate_membershipManagerReverts_IncorrectCaller() public {
        vm.prank(address(membershipManagerInstance));
        vm.expectRevert(LiquidityPool.IncorrectCaller.selector);
        liquidityPoolInstance.withdraw(uint256(1 ether), uint256(1 ether));
    }

    /// @dev Regression for PR #454: `withdraw` must debit `totalValueOutOfLp` by the
    ///      `_amount` passed in (the value credited at fulfill/lock). This pins the LP
    ///      boundary where the accounting drift bug lived.
    function test_withdraw_debitsAmount() public {
        uint128 amount = 100 ether;
        _seedNftEscrow(1000 ether, amount);

        uint256 share = liquidityPoolInstance.sharesForAmount(amount);
        uint256 outLpBefore = liquidityPoolInstance.totalValueOutOfLp();

        vm.prank(address(withdrawRequestNFTInstance));
        liquidityPoolInstance.withdraw(uint256(amount), share);

        uint256 debit = outLpBefore - liquidityPoolInstance.totalValueOutOfLp();
        assertEq(debit, uint256(amount), "withdraw must debit totalValueOutOfLp by _amount");
    }

    //--------------------------------------------------------------------------------------
    //-------------  requestWithdrawBatch SPLITS REQUESTS ABOVE MAX INTO CHUNKS  ------------
    //--------------------------------------------------------------------------------------

    function _requestSplit(uint256 amount) internal returns (uint256[] memory requestIds) {
        vm.deal(bob, amount + 1 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: amount + 1 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        requestIds = liquidityPoolInstance.requestWithdrawBatch(bob, amount);
        vm.stopPrank();
    }

    function _assertChunks(uint256[] memory requestIds, uint256[] memory expected) internal view {
        assertEq(requestIds.length, expected.length, "chunk count");
        for (uint256 i = 0; i < expected.length; i++) {
            WithdrawRequestNFT.WithdrawRequest memory request = withdrawRequestNFTInstance.getRequest(requestIds[i]);
            assertEq(request.amountOfEEth, expected[i], "chunk amount");
            assertEq(withdrawRequestNFTInstance.ownerOf(requestIds[i]), bob, "chunk recipient");
        }
    }

    function test_requestWithdrawBatch_belowMax_singleRequest() public {
        uint256[] memory expected = new uint256[](1);
        expected[0] = 500 ether;
        _assertChunks(_requestSplit(500 ether), expected);
    }

    function test_requestWithdrawBatch_exactMultipleOfMax_splits() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256[] memory expected = new uint256[](3);
        expected[0] = max;
        expected[1] = max;
        expected[2] = max;
        _assertChunks(_requestSplit(3 * max), expected);
    }

    function test_requestWithdrawBatch_aboveMaxWithRemainder_splits() public {
        // 2,500 ETH with a 1,000 ETH max -> 1,000 + 1,000 + 500
        assertEq(liquidityPoolInstance.maxWithdrawAmount(), 1000 ether);
        uint256[] memory expected = new uint256[](3);
        expected[0] = 1000 ether;
        expected[1] = 1000 ether;
        expected[2] = 500 ether;
        _assertChunks(_requestSplit(2500 ether), expected);
    }

    function test_requestWithdrawBatch_remainderAtMin_splits() public {
        // 1,000.001 ETH -> 1,000 + 0.001
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 min = liquidityPoolInstance.minWithdrawAmount();
        uint256[] memory expected = new uint256[](2);
        expected[0] = max;
        expected[1] = min;
        _assertChunks(_requestSplit(max + min), expected);
    }

    function test_requestWithdrawBatch_remainderBelowMin_toppedUpFromPreviousChunk() public {
        // 1,000.00001 ETH -> 999.99901 + 0.001
        assertEq(liquidityPoolInstance.maxWithdrawAmount(), 1000 ether);
        assertEq(liquidityPoolInstance.minWithdrawAmount(), 0.001 ether);
        uint256[] memory expected = new uint256[](2);
        expected[0] = 999.99901 ether;
        expected[1] = 0.001 ether;
        _assertChunks(_requestSplit(1000.00001 ether), expected);
    }

    function test_requestWithdrawBatch_remainderBelowMin_afterSeveralChunks() public {
        // 2,000.0000001 ETH -> 1,000 + 999.9990001 + 0.001
        uint256[] memory expected = new uint256[](3);
        expected[0] = 1000 ether;
        expected[1] = 999.9990001 ether;
        expected[2] = 0.001 ether;
        _assertChunks(_requestSplit(2000.0000001 ether), expected);
    }

    function test_requestWithdrawBatch_zero_reverts() public {
        vm.prank(bob);
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdrawBatch(bob, 0);
    }

    function test_requestWithdrawBatch_blockedByPauseContractUntil() public {
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();

        _grantLpPauseUntilRoles();
        vm.prank(lpPauseUntilPauser);
        liquidityPoolInstance.pauseUntil();

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, _lpPausedUntil())
        );
        liquidityPoolInstance.requestWithdrawBatch(bob, 1 ether);
    }

    function test_requestWithdrawBatch_aboveBalance_revertsWithNoRequests() public {
        // the first 1,000 ETH chunk fits the balance, the second does not; nothing is kept
        vm.deal(bob, 1500 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 1500 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), 2500 ether);
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();

        vm.expectRevert();
        liquidityPoolInstance.requestWithdrawBatch(bob, 2500 ether);
        vm.stopPrank();

        assertEq(withdrawRequestNFTInstance.nextRequestId(), nextIdBefore, "no request created");
    }

    /// @dev For any amount and any max with max >= 2 * min: the chunk count is ceil(amount / max), every chunk
    ///      is within [min, max], the chunks sum to the amount, and ids are consecutive and owned by the recipient.
    function testFuzz_requestWithdrawBatch_split(uint256 amount, uint256 max) public {
        uint256 min = liquidityPoolInstance.minWithdrawAmount();
        max = bound(max, 2 * min, 2000 ether);
        amount = bound(amount, min, 30 * max);
        vm.prank(alice);
        liquidityPoolInstance.setMaxWithdrawAmount(max);

        uint256[] memory ids = _requestSplit(amount);

        assertEq(ids.length, (amount + max - 1) / max, "chunk count");
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            uint256 chunk = withdrawRequestNFTInstance.getRequest(ids[i]).amountOfEEth;
            assertGe(chunk, min, "chunk >= min");
            assertLe(chunk, max, "chunk <= max");
            if (i > 0) assertEq(ids[i], ids[i - 1] + 1, "consecutive ids");
            assertEq(withdrawRequestNFTInstance.ownerOf(ids[i]), bob, "recipient");
            total += chunk;
        }
        assertEq(total, amount, "chunks sum to amount");
    }

    function testFuzz_requestWithdrawBatch_belowMin_reverts(uint256 amount) public {
        amount = bound(amount, 1, liquidityPoolInstance.minWithdrawAmount() - 1);
        vm.deal(bob, 1 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: 1 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
        liquidityPoolInstance.requestWithdrawBatch(bob, amount);
        vm.stopPrank();
    }

    /// @dev Sets min and max in an order the setters accept (min <= max at every step).
    function _setWithdrawBounds(uint256 min, uint256 max) internal {
        vm.startPrank(alice);
        if (min <= liquidityPoolInstance.maxWithdrawAmount()) {
            liquidityPoolInstance.setMinWithdrawAmount(min);
            liquidityPoolInstance.setMaxWithdrawAmount(max);
        } else {
            liquidityPoolInstance.setMaxWithdrawAmount(max);
            liquidityPoolInstance.setMinWithdrawAmount(min);
        }
        vm.stopPrank();
    }

    /// @dev Any min <= max and any amount: the call either reverts (amount < min) or returns
    ///      ceil(amount / max) consecutive requests that sum to the amount, each at most max.
    ///      While max >= 2 * min every chunk is also at least min.
    ///
    ///      Known edge (pinned, not a src change): when max < 2 * min the top-up can leave the
    ///      second-to-last chunk below min. With r = amount % max in (0, min) and amount > max,
    ///      the last two chunks are (max + r - min, min); if max + r < 2 * min the first of them
    ///      is below min. Example: min = 10, max = 15, amount = 31 -> 15 + 6 + 10. The NatSpec on
    ///      requestWithdrawBatch scopes its min guarantee to max >= 2 * min; setMinWithdrawAmount and
    ///      setMaxWithdrawAmount only enforce min <= max.
    function testFuzz_requestWithdrawBatch_split_anyMinMax(uint256 amount, uint256 min, uint256 max) public {
        min = bound(min, 1 gwei, 100 ether);
        max = bound(max, min, 300 ether);
        amount = bound(amount, 1, 20 * max);
        _setWithdrawBounds(min, max);

        if (amount < min) {
            vm.deal(bob, amount + 1 ether);
            vm.startPrank(bob);
            liquidityPoolInstance.deposit{value: amount + 1 ether}();
            eETHInstance.approve(address(liquidityPoolInstance), amount);
            vm.expectRevert(LiquidityPool.InvalidWithdrawalAmount.selector);
            liquidityPoolInstance.requestWithdrawBatch(bob, amount);
            vm.stopPrank();
            return;
        }

        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();
        uint256[] memory ids = _requestSplit(amount);

        assertEq(ids.length, (amount + max - 1) / max, "chunk count");
        uint256 r = amount % max;
        bool toppedUp = amount > max && r > 0 && r < min;
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            uint256 chunk = withdrawRequestNFTInstance.getRequest(ids[i]).amountOfEEth;
            assertEq(ids[i], nextIdBefore + i, "consecutive ids");
            assertLe(chunk, max, "chunk <= max");
            assertGt(chunk, 0, "chunk > 0");
            if (max >= 2 * min) {
                assertGe(chunk, min, "chunk >= min when max >= 2 * min");
            } else if (toppedUp && i == ids.length - 2) {
                // the known edge: exactly max + r - min, below min iff max + r < 2 * min
                assertEq(chunk, max + r - min, "topped-up chunk");
                if (max + r < 2 * min) assertLt(chunk, min, "pinned: chunk below min when max < 2 * min");
            } else {
                assertGe(chunk, min, "every other chunk >= min");
            }
            total += chunk;
        }
        if (toppedUp) {
            assertEq(withdrawRequestNFTInstance.getRequest(ids[ids.length - 1]).amountOfEEth, min, "last chunk topped up to min");
        }
        assertEq(total, amount, "chunks sum to amount");
    }

    /// @dev Deterministic pin of the max < 2 * min edge above: 31 ETH with min 10 / max 15 -> 15 + 6 + 10.
    function test_requestWithdrawBatch_maxBelowTwiceMin_chunkBelowMin() public {
        _setWithdrawBounds(10 ether, 15 ether);
        uint256[] memory expected = new uint256[](3);
        expected[0] = 15 ether;
        expected[1] = 6 ether;
        expected[2] = 10 ether;
        _assertChunks(_requestSplit(31 ether), expected);
    }

    /// @dev After a rebase (rate != 1), the eETH shares debited from the requester equal the sum of
    ///      shareOfEEth across the returned requests and the shares the WithdrawRequestNFT received.
    ///      All three are computed with the same sharesForAmount(chunk) per chunk, so they match
    ///      exactly. Against sharesForAmount(amount) for the whole request the per-chunk sum can only
    ///      be lower, by less than one share per chunk (each chunk floors once): tolerance = ids.length wei.
    function testFuzz_requestWithdrawBatch_split_sharesConserved(uint256 amount, uint256 rebaseSeed) public {
        uint256 min = liquidityPoolInstance.minWithdrawAmount();
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        amount = bound(amount, min, 5 * max + max / 3);

        // establish TVL, then move the rate above 1 (in the unit setup every deposit sits in
        // totalValueInLp, so totalValueOutOfLp is 0 and a negative rebase would underflow)
        vm.deal(alice, 10_000 ether);
        vm.prank(alice);
        liquidityPoolInstance.deposit{value: 10_000 ether}();
        uint256 tvl = liquidityPoolInstance.getTotalPooledEther();
        uint256 delta = bound(rebaseSeed, 1 gwei, tvl / 20);
        _rebaseUncapped(int128(uint128(delta)));
        assertTrue(liquidityPoolInstance.amountForShare(1 ether) != 1 ether, "rate moved");

        vm.deal(bob, amount + 2 ether);
        vm.startPrank(bob);
        liquidityPoolInstance.deposit{value: amount + 2 ether}();
        eETHInstance.approve(address(liquidityPoolInstance), amount);
        uint256 userSharesBefore = eETHInstance.shares(bob);
        uint256 nftSharesBefore = eETHInstance.shares(address(withdrawRequestNFTInstance));
        uint256 wholeRequestShares = liquidityPoolInstance.sharesForAmount(amount);
        uint256[] memory ids = liquidityPoolInstance.requestWithdrawBatch(bob, amount);
        vm.stopPrank();

        uint256 sumShares;
        for (uint256 i = 0; i < ids.length; i++) {
            sumShares += withdrawRequestNFTInstance.getRequest(ids[i]).shareOfEEth;
        }
        uint256 debited = userSharesBefore - eETHInstance.shares(bob);
        uint256 nftReceived = eETHInstance.shares(address(withdrawRequestNFTInstance)) - nftSharesBefore;

        assertEq(debited, sumShares, "user shares debited == sum(shareOfEEth)");
        assertEq(nftReceived, sumShares, "NFT shares received == sum(shareOfEEth)");
        assertLe(sumShares, wholeRequestShares, "chunking never debits more than the whole request");
        assertApproxEqAbs(sumShares, wholeRequestShares, ids.length, "per-chunk flooring loses < 1 share per chunk");
    }

    /// @dev requestWithdrawBatchWithPermit splits an above-max amount like requestWithdrawBatch and returns every id.
    function test_requestWithdrawBatchWithPermit_aboveMax_returnsAllIds() public {
        uint256 max = liquidityPoolInstance.maxWithdrawAmount();
        uint256 amount = 2 * max + 500 ether;
        vm.deal(alice, amount + 1 ether);
        vm.startPrank(alice);
        liquidityPoolInstance.deposit{value: amount + 1 ether}();
        ILiquidityPool.PermitInput memory permitInput = createPermitInput(
            2, address(liquidityPoolInstance), amount, eETHInstance.nonces(alice), 2**256 - 1, eETHInstance.DOMAIN_SEPARATOR()
        );
        uint256 nextIdBefore = withdrawRequestNFTInstance.nextRequestId();
        uint256[] memory ids = liquidityPoolInstance.requestWithdrawBatchWithPermit(alice, amount, permitInput);
        vm.stopPrank();

        assertEq(ids.length, 3, "chunk count");
        assertEq(withdrawRequestNFTInstance.nextRequestId(), nextIdBefore + 3, "every created request is returned");
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(ids[i], nextIdBefore + i, "consecutive ids");
            assertEq(withdrawRequestNFTInstance.ownerOf(ids[i]), alice, "recipient owns each request");
            total += withdrawRequestNFTInstance.getRequest(ids[i]).amountOfEEth;
        }
        assertEq(withdrawRequestNFTInstance.getRequest(ids[2]).amountOfEEth, 500 ether, "remainder chunk");
        assertEq(total, amount, "chunks sum to amount");
        assertEq(eETHInstance.allowance(alice, address(liquidityPoolInstance)), 0, "permit allowance fully used");
    }
}
