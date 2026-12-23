// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Test.sol";
import "@etherfi/oracle/EtherFiAdmin.sol";

/// Exposes EtherFiAdmin's report funding check so it can be fuzzed with any elapsed time and cap.
contract EtherFiAdminFundingHarness is EtherFiAdmin {
    constructor(ConstructorAddresses memory addrs) EtherFiAdmin(addrs, 10_000, 1_000, 7200, 100_000 ether, 1000) {}

    function validateValidatorApprovals(IEtherFiOracle.OracleReport calldata report, uint256 elapsedTime)
        external
        view
        returns (bool, bytes4)
    {
        bytes4 err = _validateValidatorApprovals(report, elapsedTime);
        return (err == bytes4(0), err);
    }

    function setCapUnchecked(uint256 cap) external {
        maxValidatorFundingAmountPerDay = cap;
    }
}

contract StakingManagerSizeStub {
    uint256 public constant MAX_VALIDATOR_SIZE_WEI = 2048 ether;
    uint256 public constant MIN_FUNDING_AMOUNT = 1 ether;
}

contract RoleRegistryTimelockStub {
    function onlyOperatingTimelock(address) external pure {}
    function onlyOperatingMultisig(address) external pure {}
}

/// Differential fuzz of the report funding rules against a reference model written the way the
/// Python and Go oracles compute their allowance: `((cap + 1) * elapsed - 1) // 86400`.
contract ValidatorFundingValidationTest is Test {
    EtherFiAdminFundingHarness internal harness;

    // Largest cap the fuzz tests draw; the contract itself accepts any cap.
    uint256 internal constant MAX_ACCEPTABLE_CAP = 1_000_000 ether;
    bytes4 internal constant ERR_LENGTH = bytes4(keccak256("ValidatorFundingLengthMismatch()"));
    bytes4 internal constant ERR_LEGACY = bytes4(keccak256("ValidatorIdNotPubkeyHash()"));
    bytes4 internal constant ERR_ORDER = bytes4(keccak256("ValidatorIdsNotAscending()"));
    bytes4 internal constant ERR_AMOUNT = bytes4(keccak256("InvalidValidatorFundingAmount()"));
    bytes4 internal constant ERR_CAP = bytes4(keccak256("ValidatorFundingExceedsDailyCap()"));

    function setUp() public {
        IEtherFiAdmin.ConstructorAddresses memory addrs = IEtherFiAdmin.ConstructorAddresses({
            etherFiOracle: address(0x1001),
            stakingManager: address(new StakingManagerSizeStub()),
            auctionManager: address(0x1003),
            etherFiNodesManager: address(0x1004),
            liquidityPool: address(0x1005),
            withdrawRequestNft: address(0x1006),
            roleRegistry: address(new RoleRegistryTimelockStub()),
            priorityWithdrawalQueue: address(0x1008)
        });
        harness = new EtherFiAdminFundingHarness(addrs);
    }

    //--------------------------------------------------------------------------------------
    // Reference model
    //--------------------------------------------------------------------------------------

    function _model(uint256[] memory ids, uint256[] memory amounts, uint256 elapsed, uint256 cap)
        internal
        pure
        returns (bool, bytes4)
    {
        if (ids.length != amounts.length) return (false, ERR_LENGTH);
        uint256 total;
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] < 2 ** 128) return (false, ERR_LEGACY);
            if (i > 0 && ids[i] <= ids[i - 1]) return (false, ERR_ORDER);
            uint256 a = amounts[i];
            if (a < 1 ether || a > 2048 ether || a % 1 gwei != 0) return (false, ERR_AMOUNT);
            total += a;
        }
        if (total > _allowance(cap, elapsed)) return (false, ERR_CAP);
        return (true, bytes4(0));
    }

    /// The largest total with `total * 1 days / elapsed <= cap`, as the off-chain oracles compute it.
    function _allowance(uint256 cap, uint256 elapsed) internal pure returns (uint256) {
        return ((cap + 1) * elapsed - 1) / 1 days;
    }

    function _report(uint256[] memory ids, uint256[] memory amounts)
        internal
        pure
        returns (IEtherFiOracle.OracleReport memory r)
    {
        r.validatorsToApprove = ids;
        r.validatorFundingAmounts = amounts;
    }

    function _check(uint256[] memory ids, uint256[] memory amounts, uint256 elapsed, uint256 cap) internal {
        harness.setCapUnchecked(cap);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), elapsed);
        (bool wantOk, bytes4 wantErr) = _model(ids, amounts, elapsed, cap);
        assertEq(ok, wantOk, "validity differs from model");
        _assertErr(err, wantErr, "reason differs from model");
    }

    function _assertErr(bytes4 a, bytes4 b) internal pure {
        assertEq(bytes32(a), bytes32(b));
    }

    function _assertErr(bytes4 a, bytes4 b, string memory message) internal pure {
        assertEq(bytes32(a), bytes32(b), message);
    }

    function _sortAscending(uint256[] memory a) internal pure {
        for (uint256 i = 1; i < a.length; i++) {
            uint256 v = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > v) {
                a[j] = a[j - 1];
                j--;
            }
            a[j] = v;
        }
    }

    function _hashId(uint256 seed) internal pure returns (uint256) {
        uint256 id = uint256(keccak256(abi.encode("id", seed)));
        return id < 2 ** 128 ? id | (1 << 255) : id;
    }

    function _one(uint256 id, uint256 amount) internal pure returns (uint256[] memory ids, uint256[] memory amounts) {
        ids = new uint256[](1);
        amounts = new uint256[](1);
        ids[0] = id;
        amounts[0] = amount;
    }

    /// Edge amounts mixed with random whole-gwei amounts, so most draws exercise a boundary.
    function _amount(uint256 seed) internal pure returns (uint256) {
        uint256 pick = seed % 12;
        if (pick == 0) return 0;
        if (pick == 1) return 1 ether - 1 gwei;
        if (pick == 2) return 1 ether;
        if (pick == 3) return 2048 ether;
        if (pick == 4) return 2048 ether + 1 gwei;
        if (pick == 5) return 31 ether + 1; // not whole gwei
        if (pick == 6) return type(uint256).max;
        return 1 ether + ((seed >> 8) % (2047 ether / 1 gwei + 1)) * 1 gwei;
    }

    function _id(uint256 seed) internal pure returns (uint256) {
        uint256 pick = seed % 16;
        if (pick == 0) return 0;
        if (pick == 1) return 2 ** 128 - 1;
        if (pick == 2) return seed >> 200; // small legacy-looking id
        if (pick == 3) return 2 ** 128;
        return _hashId(seed);
    }

    //--------------------------------------------------------------------------------------
    // Differential fuzz
    //--------------------------------------------------------------------------------------

    function testFuzz_matchesReferenceModel(uint256 seed, uint8 idsLen, uint8 amountsLen, uint256 elapsed, uint256 cap)
        public
    {
        idsLen = uint8(bound(idsLen, 0, 64));
        // Mostly equal lengths so the per-entry checks run; sometimes off by a few.
        amountsLen = seed % 8 == 0 ? uint8(bound(amountsLen, 0, 64)) : idsLen;
        elapsed = bound(elapsed, 12, 365 days);
        cap = bound(cap, 0, MAX_ACCEPTABLE_CAP * 2);

        uint256[] memory ids = new uint256[](idsLen);
        uint256[] memory amounts = new uint256[](amountsLen);
        // Most draws use only well-formed entries so the cap comparison is reached.
        bool clean = seed % 3 != 0;
        for (uint256 i = 0; i < idsLen; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, "id", i)));
            ids[i] = clean ? _hashId(s) : _id(s);
        }
        // Clean draws are sorted; a few dirty draws are sorted too so later checks are reached.
        if (clean || seed % 5 == 0) _sortAscending(ids);
        for (uint256 i = 0; i < amountsLen; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, "amount", i)));
            amounts[i] = clean ? 1 ether + (s % (2047 ether / 1 gwei + 1)) * 1 gwei : _amount(s);
        }
        _check(ids, amounts, elapsed, cap);
    }

    function testFuzz_capBoundaryMatchesOffchainAllowance(uint256 elapsedSlots, uint256 cap) public {
        elapsedSlots = bound(elapsedSlots, 1, 30 * 7200);
        cap = bound(cap, 1 ether, MAX_ACCEPTABLE_CAP);
        uint256 elapsed = elapsedSlots * 12;

        // The allowance floored to whole gwei, then split into legal per-validator amounts.
        uint256 allowance = (_allowance(cap, elapsed) / 1 gwei) * 1 gwei;
        vm.assume(allowance >= 1 ether);
        uint256 n = (allowance + 2048 ether - 1) / 2048 ether;
        vm.assume(n <= 512);

        (uint256[] memory ids, uint256[] memory amounts) = _split(allowance, n);
        harness.setCapUnchecked(cap);
        (bool ok,) = harness.validateValidatorApprovals(_report(ids, amounts), elapsed);
        assertTrue(ok, "exact allowance must pass");
        assertLe(Math.mulDiv(allowance, 1 days, elapsed), cap);

        // One more gwei on the last entry, if that stays a legal amount, must fail the cap.
        if (amounts[n - 1] + 1 gwei <= 2048 ether) {
            amounts[n - 1] += 1 gwei;
            bool overByGweiIsOverCap = Math.mulDiv(allowance + 1 gwei, 1 days, elapsed) > cap;
            (ok,) = harness.validateValidatorApprovals(_report(ids, amounts), elapsed);
            assertEq(ok, !overByGweiIsOverCap);
        }
        _check(ids, amounts, elapsed, cap);
    }

    function _split(uint256 total, uint256 n) internal pure returns (uint256[] memory ids, uint256[] memory amounts) {
        ids = new uint256[](n);
        amounts = new uint256[](n);
        uint256 left = total;
        for (uint256 i = 0; i < n; i++) {
            ids[i] = _hashId(i);
            uint256 a = left > 2048 ether ? 2048 ether : left;
            // Keep the remainder at or above 1 ETH so every entry is legal.
            if (left - a != 0 && left - a < 1 ether) a -= 1 ether;
            amounts[i] = a;
            left -= a;
        }
        require(left == 0, "split did not spend the total");
        _sortAscending(ids);
    }

    /// The pre-gwei boundary, in wei: the allowance itself passes, one wei above fails.
    function testFuzz_capPredicateAtWeiBoundary(uint256 elapsedSlots, uint256 cap) public view {
        elapsedSlots = bound(elapsedSlots, 1, 30 * 7200);
        cap = bound(cap, 0, MAX_ACCEPTABLE_CAP);
        uint256 elapsed = elapsedSlots * 12;
        uint256 allowance = _allowance(cap, elapsed);
        assertLe(Math.mulDiv(allowance, 1 days, elapsed), cap);
        assertGt(Math.mulDiv(allowance + 1, 1 days, elapsed), cap);
    }

    function testFuzz_capZeroRejectsAnyFunding(uint256 amountSeed, uint256 elapsed) public {
        elapsed = bound(elapsed, 12, 365 days);
        uint256 amount = 1 ether + (amountSeed % (2047 ether / 1 gwei + 1)) * 1 gwei;
        (uint256[] memory ids, uint256[] memory amounts) = _one(_hashId(amountSeed), amount);
        harness.setCapUnchecked(0);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), elapsed);
        assertFalse(ok);
        _assertErr(err, ERR_CAP);
    }

    function testFuzz_lengthMismatchRejected(uint8 a, uint8 b) public {
        a = uint8(bound(a, 0, 40));
        b = uint8(bound(b, 0, 40));
        vm.assume(a != b);
        uint256[] memory ids = new uint256[](a);
        uint256[] memory amounts = new uint256[](b);
        for (uint256 i = 0; i < a; i++) ids[i] = _hashId(i);
        for (uint256 i = 0; i < b; i++) amounts[i] = 32 ether;
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertFalse(ok);
        _assertErr(err, ERR_LENGTH);
    }

    function testFuzz_legacyIdRejected(uint128 legacyId) public {
        (uint256[] memory ids, uint256[] memory amounts) = _one(uint256(legacyId), 31 ether);
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertFalse(ok);
        _assertErr(err, ERR_LEGACY);
    }

    /// Any cap is accepted, 0 included, and the update is announced.
    function testFuzz_capSetterAcceptsAnyValue(uint256 cap) public {
        vm.expectEmit(address(harness));
        emit EtherFiAdmin.MaxValidatorFundingAmountPerDayUpdated(cap);
        harness.updateMaxValidatorFundingAmountPerDay(cap);
        assertEq(harness.maxValidatorFundingAmountPerDay(), cap);
    }

    //--------------------------------------------------------------------------------------
    // Named cases
    //--------------------------------------------------------------------------------------

    function test_emptyListsAreValidEvenWithCapZero() public {
        _check(new uint256[](0), new uint256[](0), 12, 0);
        harness.setCapUnchecked(0);
        (bool ok,) = harness.validateValidatorApprovals(_report(new uint256[](0), new uint256[](0)), 12);
        assertTrue(ok);
    }

    /// A report that funds nobody returns before reading StakingManager's bounds.
    function test_emptyReportSkipsStakingManagerReads() public {
        address sm = address(harness.stakingManager());
        vm.expectCall(sm, abi.encodeWithSignature("MIN_FUNDING_AMOUNT()"), 0);
        vm.expectCall(sm, abi.encodeWithSignature("MAX_VALIDATOR_SIZE_WEI()"), 0);
        (bool ok,) = harness.validateValidatorApprovals(_report(new uint256[](0), new uint256[](0)), 12);
        assertTrue(ok);
    }

    /// A report that funds someone still reads them, once each.
    function test_fundingReportReadsStakingManagerBoundsOnce() public {
        address sm = address(harness.stakingManager());
        harness.setCapUnchecked(1_000_000 ether);
        (uint256[] memory ids, uint256[] memory amounts) = _one(_hashId(1), 31 ether);
        vm.expectCall(sm, abi.encodeWithSignature("MIN_FUNDING_AMOUNT()"), 1);
        vm.expectCall(sm, abi.encodeWithSignature("MAX_VALIDATOR_SIZE_WEI()"), 1);
        (bool ok,) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertTrue(ok);
    }

    function test_duplicateIdRejected() public {
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (_hashId(1), _hashId(1));
        uint256[] memory amounts = new uint256[](2);
        (amounts[0], amounts[1]) = (31 ether, 31 ether);
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertFalse(ok);
        _assertErr(err, ERR_ORDER);
    }

    function test_descendingPairRejected() public {
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = ((1 << 255) + 1, 1 << 255);
        uint256[] memory amounts = new uint256[](2);
        (amounts[0], amounts[1]) = (31 ether, 31 ether);
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertFalse(ok);
        _assertErr(err, ERR_ORDER);
    }

    function test_strictlyAscendingListPasses() public {
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (1 << 128, (1 << 128) + 1, type(uint256).max);
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (1 ether, 2048 ether, 31 ether);
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        (bool ok,) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
        assertTrue(ok);
    }

    function test_idBoundaries() public {
        uint256[4] memory cases = [uint256(0), 1, 2 ** 128 - 1, 2 ** 128];
        bool[4] memory valid = [false, false, false, true];
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        for (uint256 i = 0; i < cases.length; i++) {
            (uint256[] memory ids, uint256[] memory amounts) = _one(cases[i], 31 ether);
            (bool ok,) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
            assertEq(ok, valid[i]);
        }
    }

    function test_amountBoundaries() public {
        uint256[9] memory cases = [
            uint256(0), 1 ether - 1 gwei, 1 ether - 1, 1 ether, 2048 ether,
            2048 ether + 1, 2048 ether + 1 gwei, 31 ether + 1, type(uint256).max
        ];
        bool[9] memory valid = [false, false, false, true, true, false, false, false, false];
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        for (uint256 i = 0; i < cases.length; i++) {
            (uint256[] memory ids, uint256[] memory amounts) = _one(_hashId(i), cases[i]);
            (bool ok, bytes4 err) = harness.validateValidatorApprovals(_report(ids, amounts), 1 days);
            assertEq(ok, valid[i]);
            if (!valid[i]) _assertErr(err, ERR_AMOUNT);
        }
    }

    /// `_validateReport` rejects a zero-slot report before the funding check, so the funding
    /// check's division never sees elapsedTime 0. The harness call shows the division would panic.
    function test_elapsedZeroNeverReachesFundingCheck() public {
        (uint256[] memory ids, uint256[] memory amounts) = _one(_hashId(1), 31 ether);
        harness.setCapUnchecked(MAX_ACCEPTABLE_CAP);
        vm.expectRevert(stdError.divisionError);
        harness.validateValidatorApprovals(_report(ids, amounts), 0);
    }
}
