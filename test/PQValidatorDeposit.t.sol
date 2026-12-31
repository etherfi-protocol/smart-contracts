// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {PQNodeSetup} from "@tests/common/PQNodeSetup.sol";
import {CredentialDepositContract, IVerifier} from "@tests/common/CredentialDepositContract.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {IStakingManager} from "@etherfi/staking/interfaces/IStakingManager.sol";
import {IAuctionManager} from "@etherfi/staking/interfaces/IAuctionManager.sol";
import {IEtherFiNodesManager} from "@etherfi/staking/interfaces/IEtherFiNodesManager.sol";
import {
    IEtherFiRateLimiter
} from "@etherfi/governance/rate-limiting/interfaces/IEtherFiRateLimiter.sol";
import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {LibCall} from "solady/utils/LibCall.sol";
import {Vm} from "forge-std/Vm.sol";

contract TestSystemRegistry {
    mapping(bytes32 => bytes32) public getValue;

    function setValue(bytes32 key, bytes32 value) external {
        getValue[key] = value;
    }
}

/// @dev Accepts a proof only when its first byte is set. The real verifier needs a signed XMSS key.
contract TestVerifier {
    function verify(bytes calldata, bytes calldata, bytes calldata proof)
        external
        pure
        returns (uint256)
    {
        return uint8(proof[0]);
    }
}

/// @dev Runs our deposits against the reference contract published with EIP-8394.
abstract contract PQDepositSetup is PQNodeSetup {
    address internal constant SYSTEM = 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE;

    address internal depositContract;
    address internal verifier;

    function _deployDepositContract() internal {
        verifier = address(new TestVerifier());
        depositContract = address(
            new CredentialDepositContract(address(new TestSystemRegistry()), verifier)
        );
    }

    function _setInhibited(bool inhibited) internal {
        vm.prank(SYSTEM);
        (bool success,) = depositContract.call(abi.encodePacked(hex"80", inhibited));
        assertTrue(success);
    }

    function _deposit(uint256 seed, uint256 amount)
        internal
        pure
        returns (IStakingManager.PQDepositData memory data)
    {
        bytes memory proof = new bytes(2264);
        proof[0] = 0x01;
        data = IStakingManager.PQDepositData({
            xmssPubkey: abi.encodePacked(bytes32(seed), bytes8(uint64(1))),
            vrfRoot: abi.encodePacked(bytes32(seed), bytes8(uint64(2))),
            proof: proof,
            amount: amount
        });
    }

    function _one(IStakingManager.PQDepositData memory data)
        internal
        pure
        returns (IStakingManager.PQDepositData[] memory deposits)
    {
        deposits = new IStakingManager.PQDepositData[](1);
        deposits[0] = data;
    }

    function _ids(uint256 first, uint256 count) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = first + i;
        }
    }
}

contract PQValidatorDepositTest is PQDepositSetup {
    StakingManager internal staker;
    address internal oracle = makeAddr("oracle operations");
    bytes32 internal limit;

    function setUp() public {
        _setUpCurrentNode();
        _deployDepositContract();
        _setInhibited(false);
        staker = StakingManager(payable(staking));
        vm.prank(timelock);
        staker.setPQDepositContract(depositContract);
        roles.grantRole(roles.ORACLE_OPERATIONS_ROLE(), oracle);
        limit = staker.PQ_DEPOSIT_LIMIT_ID();
        vm.startPrank(timelock);
        limiter.createNewLimiter(limit, 16384e9, 0);
        limiter.updateConsumers(limit, staking, true);
        vm.stopPrank();
        vm.mockCall(auction, abi.encodePacked(IAuctionManager.isBidActive.selector), abi.encode(true));
        vm.mockCall(
            auction, abi.encodePacked(IAuctionManager.updateSelectedBidInformation.selector), ""
        );
        vm.deal(pool, 100_000 ether);
    }

    function _registerOne(IStakingManager.PQDepositData memory data, uint256 id) private {
        vm.prank(pool);
        staker.registerPQValidators(_one(data), _ids(id, 1), address(node));
    }

    function _create(IStakingManager.PQDepositData memory data, uint256 id, uint256 value) private {
        vm.prank(pool);
        staker.createPQValidators{value: value}(_one(data), _ids(id, 1), address(node));
    }

    function test_fullDepositReachesTheReferenceContractInOneCall() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 8192 ether);
        _registerOne(data, 1);

        // 8,192 ETH is 0x077359400000 gwei. SSZ stores it little-endian.
        bytes memory config = abi.encodePacked(
            data.xmssPubkey, data.vrfRoot, address(node), hex"0000405973070000"
        );
        bytes32 digest = keccak256(
            abi.encodePacked(keccak256("PQ validator deposit v1"), block.chainid, config)
        );
        vm.expectCall(
            verifier,
            abi.encodeCall(
                IVerifier.verify, (data.xmssPubkey, abi.encodePacked(digest, bytes8(0)), data.proof)
            )
        );
        vm.recordLogs();
        _create(data, 1, 8192 ether);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 receipts;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != depositContract) continue;
            ++receipts;
            assertEq(logs[i].topics.length, 0);
            assertEq(logs[i].data, abi.encodePacked(hex"07", config, hex"0000405973070000"));
        }
        assertEq(receipts, 1);
        assertEq(depositContract.balance, 8192 ether);
        assertEq(limiter.consumable(limit), 8192e9);
        bytes32 hash =
            manager.calculateValidatorPubkeyHash(abi.encodePacked(bytes8(0), data.xmssPubkey));
        assertEq(address(manager.etherFiNodeFromPubkeyHash(hash)), address(node));
    }

    function testFuzz_amountIsEncodedAsTheReferenceContractReadsIt(uint256 gweiAmount) public {
        gweiAmount = bound(gweiAmount, 32e9, 8192e9);
        IStakingManager.PQDepositData memory data = _deposit(7, gweiAmount * 1 gwei);
        _registerOne(data, 1);
        _create(data, 1, data.amount);
        assertEq(depositContract.balance, data.amount);
    }

    function test_batchFundsEachValidator() public {
        IStakingManager.PQDepositData[] memory deposits = new IStakingManager.PQDepositData[](2);
        deposits[0] = _deposit(1, 32 ether);
        deposits[1] = _deposit(2, 7500 ether);
        vm.startPrank(pool);
        staker.registerPQValidators(deposits, _ids(1, 2), address(node));
        staker.createPQValidators{value: 7532 ether}(deposits, _ids(1, 2), address(node));
        vm.stopPrank();
        assertEq(depositContract.balance, 7532 ether);
    }

    function test_createNeedsTheExactRegisteredDataOnce() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        vm.expectRevert(IStakingManager.InvalidValidatorCreationStatus.selector);
        _create(data, 1, 32 ether);

        _registerOne(data, 1);
        IStakingManager.PQDepositData memory changed = _deposit(8, 32 ether);
        vm.expectRevert(IStakingManager.InvalidValidatorCreationStatus.selector);
        _create(changed, 1, 32 ether);
        data.amount = 33 ether;
        vm.expectRevert(IStakingManager.InvalidValidatorCreationStatus.selector);
        _create(data, 1, 33 ether);
        data.amount = 32 ether;
        _create(data, 1, 32 ether);
        vm.expectRevert(IStakingManager.InvalidValidatorCreationStatus.selector);
        _create(data, 1, 32 ether);
    }

    function test_aFrontRunDepositRevertsAndKeepsOurETH() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        _registerOne(data, 1);
        address attacker = makeAddr("attacker");
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool success,) = depositContract.call{value: 1 ether}(
            abi.encodePacked(
                hex"07",
                data.xmssPubkey,
                data.vrfRoot,
                attacker,
                hex"0000405973070000",
                hex"00ca9a3b00000000",
                data.proof
            )
        );
        assertTrue(success);

        uint256 before = pool.balance;
        vm.expectRevert();
        _create(data, 1, 32 ether);
        assertEq(pool.balance, before);
        assertEq(limiter.consumable(limit), 16384e9);
    }

    function test_invalidProofAndInhibitedContractMoveNothing() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        data.proof[0] = 0x00;
        _registerOne(data, 1);
        vm.expectRevert();
        _create(data, 1, 32 ether);

        data = _deposit(8, 32 ether);
        _registerOne(data, 2);
        _setInhibited(true);
        vm.expectRevert();
        _create(data, 2, 32 ether);
        assertEq(depositContract.balance, 0);
        _setInhibited(false);
        _create(data, 2, 32 ether);
        assertEq(depositContract.balance, 32 ether);
    }

    function test_limitCapsNewStake() public {
        for (uint256 i = 1; i <= 3; ++i) {
            _registerOne(_deposit(i, 8192 ether), i);
        }
        _create(_deposit(1, 8192 ether), 1, 8192 ether);
        _create(_deposit(2, 8192 ether), 2, 8192 ether);
        vm.expectRevert(IEtherFiRateLimiter.LimitExceeded.selector);
        _create(_deposit(3, 8192 ether), 3, 8192 ether);
    }

    function test_rejectsWrongValueSizesAndLengths() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        _registerOne(data, 1);
        vm.expectRevert(IStakingManager.InvalidDepositData.selector);
        _create(data, 1, 33 ether);

        uint256[4] memory amounts = [uint256(0), 32 ether - 1 gwei, 8192 ether + 1 gwei, 32 ether + 1];
        for (uint256 i; i < amounts.length; ++i) {
            _rejectRegistration(_deposit(8, amounts[i]));
        }
        data = _deposit(8, 32 ether);
        data.xmssPubkey = new bytes(48);
        _rejectRegistration(data);
        data = _deposit(8, 32 ether);
        data.vrfRoot = new bytes(39);
        _rejectRegistration(data);
        data = _deposit(8, 32 ether);
        data.proof = new bytes(2263);
        _rejectRegistration(data);
    }

    function _rejectRegistration(IStakingManager.PQDepositData memory data) private {
        vm.expectRevert(IStakingManager.InvalidDepositData.selector);
        _registerOne(data, 2);
    }

    function test_rejectsNodesWithAPodAndInactiveBids() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        vm.mockCall(auction, abi.encodeCall(IAuctionManager.isBidActive, (9)), abi.encode(false));
        vm.expectRevert(IStakingManager.InactiveBid.selector);
        _registerOne(data, 9);

        _registerOne(data, 1);
        address pod = makeAddr("pod");
        _setPod(address(node), pod);
        vm.mockCall(pod, abi.encodeWithSignature("restakingDisabled()"), abi.encode(false));
        vm.expectRevert(IStakingManager.InvalidEtherFiNode.selector);
        _create(data, 1, 32 ether);
        vm.expectRevert(IStakingManager.InvalidEtherFiNode.selector);
        _registerOne(_deposit(8, 32 ether), 2);
    }

    function test_oracleCanInvalidateARegistration() public {
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        _registerOne(data, 1);
        vm.expectRevert(RoleRegistry.OnlyOracleOperations.selector);
        staker.invalidateRegisteredPQValidator(data, 1, address(node));
        vm.prank(oracle);
        staker.invalidateRegisteredPQValidator(data, 1, address(node));
        vm.expectRevert(IStakingManager.InvalidValidatorCreationStatus.selector);
        _create(data, 1, 32 ether);
    }

    function test_onlyTheLiquidityPoolMayRegisterOrCreate() public {
        IStakingManager.PQDepositData[] memory deposits = _one(_deposit(7, 32 ether));
        uint256[] memory ids = _ids(1, 1);
        vm.expectRevert(IStakingManager.InvalidCaller.selector);
        staker.registerPQValidators(deposits, ids, address(node));
        vm.expectRevert(IStakingManager.InvalidCaller.selector);
        staker.createPQValidators(deposits, ids, address(node));
    }

    function test_depositContractIsSetOnceByTheTimelock() public {
        address next = address(new TestVerifier());
        vm.prank(timelock);
        vm.expectRevert(IStakingManager.InvalidPQDepositContract.selector);
        staker.setPQDepositContract(next);

        _setUpCurrentNode();
        staker = StakingManager(payable(staking));
        vm.prank(safe);
        vm.expectRevert(RoleRegistry.OnlyOperatingTimelock.selector);
        staker.setPQDepositContract(next);
        vm.prank(timelock);
        vm.expectRevert(IStakingManager.InvalidPQDepositContract.selector);
        staker.setPQDepositContract(makeAddr("no code"));
        vm.prank(timelock);
        staker.setPQDepositContract(next);
        assertEq(staker.pqDepositContract(), next);
    }

    function test_depositsWaitUntilTheContractIsSet() public {
        _setUpCurrentNode();
        staker = StakingManager(payable(staking));
        vm.startPrank(timelock);
        limiter.createNewLimiter(limit, 16384e9, 0);
        limiter.updateConsumers(limit, staking, true);
        vm.stopPrank();
        IStakingManager.PQDepositData memory data = _deposit(7, 32 ether);
        _registerOne(data, 1);
        vm.expectRevert(LibCall.TargetIsNotContract.selector);
        _create(data, 1, 32 ether);
    }
}
