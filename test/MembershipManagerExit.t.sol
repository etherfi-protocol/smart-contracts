// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "@tests/TestSetup.sol";
import "@tests/common/PlaceholderImpl.sol";
import "@etherfi/archive/membership/MembershipManager.sol";
import "@etherfi/archive/membership/MembershipNFT.sol";

/// @dev Exposes test-only seeding of V1 token and tier-vault state. MembershipNFT has no
///      mint path anymore, so the ERC-1155 balance itself is written with stdstore.
contract MembershipManagerExitHarness is MembershipManager {
    constructor(address _eETH, address _liquidityPool, address _membershipNFT, address _roleRegistry, address _blacklister)
        MembershipManager(_eETH, _liquidityPool, _membershipNFT, _roleRegistry, _blacklister) {}

    function seedTier() external {
        tierVaults.push(TierVault({totalPooledEEthShares: 0, totalVaultShares: 0}));
    }

    function seedToken(uint256 _tokenId, uint8 _tier, uint96 _vaultShare, uint128 _eEthShare) external {
        tokenData[_tokenId] = TokenData({
            vaultShare: _vaultShare,
            baseLoyaltyPoints: 0,
            baseTierPoints: 0,
            prevPointsAccrualTimestamp: uint32(block.timestamp),
            prevTopUpTimestamp: 0,
            tier: _tier,
            version: 1
        });
        tierVaults[_tier].totalVaultShares += _vaultShare;
        tierVaults[_tier].totalPooledEEthShares += _eEthShare;
    }

    function setVersion(uint256 _tokenId, uint8 _version) external {
        tokenData[_tokenId].version = _version;
    }

    /// @dev Adds vault shares with no token behind them, as the old rounding-down withdrawals left in tier totals
    function seedOrphan(uint8 _tier, uint128 _vaultShare, uint128 _eEthShare) external {
        tierVaults[_tier].totalVaultShares += _vaultShare;
        tierVaults[_tier].totalPooledEEthShares += _eEthShare;
    }
}

contract MembershipManagerExitTest is TestSetup {
    using stdStorage for StdStorage;

    // slot 261 packs burnFee (offset 14) and burnFeeWaiverPeriodInDays (offset 30)
    uint256 constant FEE_SLOT = 261;

    MembershipManagerExitHarness mm;
    MembershipNFT mnft;

    address opsMultisig = makeAddr("opsMultisig");
    address upgradeTimelock = makeAddr("upgradeTimelock");
    address holderA = makeAddr("holderA");
    address holderB = makeAddr("holderB");
    address treasuryRecipient = makeAddr("treasuryRecipient");
    address clawbackRecipient = makeAddr("clawbackRecipient");

    function setUp() public {
        setUpTests();

        UUPSProxy mmProxy = new UUPSProxy(address(new PlaceholderImpl()), "");
        MembershipNFT mnftImpl = new MembershipNFT(
            address(liquidityPoolInstance), address(mmProxy), address(roleRegistryInstance), address(blacklisterInstance)
        );
        UUPSProxy mnftProxy = new UUPSProxy(
            address(mnftImpl), abi.encodeWithSelector(MembershipNFT.initialize.selector, "", address(mmProxy))
        );
        MembershipManagerExitHarness mmImpl = new MembershipManagerExitHarness(
            address(eETHInstance), address(liquidityPoolInstance), address(mnftProxy), address(roleRegistryInstance), address(blacklisterInstance)
        );
        PlaceholderImpl(address(mmProxy)).upgradeTo(address(mmImpl));

        mm = MembershipManagerExitHarness(payable(address(mmProxy)));
        mnft = MembershipNFT(address(mnftProxy));

        // upgradeTimelock holds only the upgrade timelock role, so the clawback tests check that role alone
        vm.startPrank(roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), opsMultisig);
        roleRegistryInstance.grantRole(roleRegistryInstance.UPGRADE_TIMELOCK_ROLE(), upgradeTimelock);
        vm.stopPrank();

        // Fund the MembershipManager with eETH the same way the old wrap flow did.
        vm.deal(address(mm), 10 ether);
        vm.prank(address(mm));
        liquidityPoolInstance.deposit{value: 10 ether}();

        // Two NFTs in tier 0 splitting the 10 eETH: A holds 6, B holds 4.
        mm.seedTier();
        mm.seedToken(1, 0, 6 ether, uint128(eETHInstance.shares(address(mm)) * 6 / 10));
        mm.seedToken(2, 0, 4 ether, uint128(eETHInstance.shares(address(mm)) * 4 / 10));
        _giveNft(holderA, 1);
        _giveNft(holderB, 2);
    }

    // ---- helpers ----

    function _giveNft(address _owner, uint256 _tokenId) internal {
        stdstore.target(address(mnft)).sig("balanceOf(address,uint256)").with_key(_owner).with_key(_tokenId).checked_write(1);
    }

    function _setBurnFee(uint16 _burnFee, uint16 _waiverPeriodInDays) internal {
        uint256 word = uint256(vm.load(address(mm), bytes32(FEE_SLOT)));
        word &= ~(uint256(0xffff) << (14 * 8));
        word &= ~(uint256(0xffff) << (30 * 8));
        word |= uint256(_burnFee) << (14 * 8);
        word |= uint256(_waiverPeriodInDays) << (30 * 8);
        vm.store(address(mm), bytes32(FEE_SLOT), bytes32(word));
    }

    function _ids(uint256 _tokenId) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = _tokenId;
    }

    function _owners(address _owner) internal pure returns (address[] memory owners) {
        owners = new address[](1);
        owners[0] = _owner;
    }

    function _exit(uint256 _tokenId, address _owner) internal {
        vm.prank(_owner);
        mm.unwrapForEEthAndBurn(_ids(_tokenId));
    }

    function _clawback(uint256 _tokenId, address _owner) internal {
        vm.prank(upgradeTimelock);
        mm.clawback(_ids(_tokenId), _owners(_owner), clawbackRecipient);
    }

    function _pause() internal {
        vm.prank(owner);
        mm.pause();
    }

    function _blacklist(address _user) internal {
        vm.prank(owner);
        blacklisterInstance.blacklistUser(_user);
    }

    // ---- holder exit ----

    function test_unwrapForEEthAndBurn_paysOwnerAndBurnsNft() public {
        uint256 value = mnft.valueOf(1);

        vm.expectEmit(true, true, false, false, address(mm));
        emit MembershipManager.NftUnwrappedForEEth(holderA, 1, 0, 0, 0);
        _exit(1, holderA);

        assertApproxEqAbs(eETHInstance.balanceOf(holderA), value, 2, "owner did not receive the NFT's eETH");
        assertEq(mnft.balanceOf(holderA, 1), 0, "NFT not burned");
        (,,,,,, uint8 version) = mm.tokenData(1);
        assertEq(version, 0, "tokenData not cleared");
    }

    function test_unwrapForEEthAndBurn_chargesBurnFeeAndKeepsItInContract() public {
        _setBurnFee(500, 10_000); // 0.5 ETH fee, waiver period never met
        (, uint256 burnFeeAmount,) = mm.getFees();
        assertEq(burnFeeAmount, 0.5 ether);
        uint256 value = mnft.valueOf(1);

        _exit(1, holderA);

        assertApproxEqAbs(eETHInstance.balanceOf(holderA), value - 0.5 ether, 2, "fee not deducted");
        assertApproxEqAbs(eETHInstance.balanceOf(address(mm)), 10 ether - value + 0.5 ether, 2, "fee not retained");
    }

    function test_unwrapForEEthAndBurn_capsFeeAtNftValue() public {
        _setBurnFee(type(uint16).max, 10_000); // ~65.5 ETH fee, larger than either NFT

        _exit(2, holderB);

        assertEq(eETHInstance.balanceOf(holderB), 0, "owner should receive nothing when fee exceeds value");
        assertEq(mnft.balanceOf(holderB, 2), 0, "NFT must still be burned");
    }

    function test_unwrapForEEthAndBurn_batchOfOwnNfts() public {
        // Move B's NFT to A so A holds both
        stdstore.target(address(mnft)).sig("balanceOf(address,uint256)").with_key(holderB).with_key(uint256(2)).checked_write(uint256(0));
        _giveNft(holderA, 2);
        uint256 value = mnft.valueOf(1) + mnft.valueOf(2);
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (1, 2);

        vm.prank(holderA);
        mm.unwrapForEEthAndBurn(ids);

        assertEq(mnft.balanceOf(holderA, 1) + mnft.balanceOf(holderA, 2), 0, "NFTs not burned");
        assertApproxEqAbs(eETHInstance.balanceOf(holderA), value, 2, "owner not paid for both NFTs");
        (uint128 totalPooledEEthShares, uint128 totalVaultShares) = mm.tierVaults(0);
        assertEq(totalVaultShares, 0, "tier vault shares not emptied");
        assertEq(totalPooledEEthShares, 0, "tier eETH shares not emptied");
    }

    function test_unwrapForEEthAndBurn_revertsForNonOwner() public {
        vm.prank(holderB);
        vm.expectRevert(MembershipManager.OnlyTokenOwner.selector);
        mm.unwrapForEEthAndBurn(_ids(1));
    }

    function test_unwrapForEEthAndBurn_revertsIfBatchHasAnotherOwnersNft() public {
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (1, 2);

        vm.prank(holderA);
        vm.expectRevert(MembershipManager.OnlyTokenOwner.selector);
        mm.unwrapForEEthAndBurn(ids);
    }

    function test_unwrapForEEthAndBurn_revertsForWrongVersion() public {
        mm.setVersion(1, 0);

        vm.prank(holderA);
        vm.expectRevert(MembershipManager.WrongVersion.selector);
        mm.unwrapForEEthAndBurn(_ids(1));
    }

    function test_unwrapForEEthAndBurn_revertsWhenPaused() public {
        _pause();

        vm.prank(holderA);
        vm.expectRevert(Pausable.ContractPaused.selector);
        mm.unwrapForEEthAndBurn(_ids(1));
    }

    function test_unwrapForEEthAndBurn_revertsForBlacklistedHolder() public {
        _blacklist(holderA);

        vm.prank(holderA);
        vm.expectRevert(abi.encodeWithSelector(Blacklister.BlacklistedUser.selector, holderA));
        mm.unwrapForEEthAndBurn(_ids(1));
    }

    function testFuzz_unwrapForEEthAndBurn_accounting(uint96 depositAmount, uint16 burnFee, bool waiverMet) public {
        depositAmount = uint96(bound(depositAmount, 1 gwei, 1_000 ether));
        _setBurnFee(burnFee, waiverMet ? 0 : 10_000);

        // A third NFT in a fresh tier backed by a fuzzed deposit
        uint256 sharesBefore = eETHInstance.shares(address(mm));
        vm.deal(address(mm), depositAmount);
        vm.prank(address(mm));
        liquidityPoolInstance.deposit{value: depositAmount}();
        uint128 eEthShare = uint128(eETHInstance.shares(address(mm)) - sharesBefore);
        mm.seedTier();
        mm.seedToken(3, 1, uint96(eEthShare), eEthShare);
        _giveNft(holderA, 3);

        uint256 value = liquidityPoolInstance.amountForShare(eEthShare);
        uint256 expectedFee = waiverMet ? 0 : (uint256(burnFee) * 0.001 ether < value ? uint256(burnFee) * 0.001 ether : value);
        uint256 mmBefore = eETHInstance.balanceOf(address(mm));

        _exit(3, holderA);

        assertApproxEqAbs(eETHInstance.balanceOf(holderA), value - expectedFee, 2, "holder payout");
        assertApproxEqAbs(mmBefore - eETHInstance.balanceOf(address(mm)), value - expectedFee, 2, "contract outflow");
        (uint128 totalPooledEEthShares, uint128 totalVaultShares) = mm.tierVaults(1);
        assertEq(totalVaultShares, 0, "tier vault shares not decremented");
        assertEq(totalPooledEEthShares, 0, "tier eETH shares not decremented");
        assertEq(mnft.balanceOf(holderA, 3), 0, "NFT not burned");
    }

    // ---- clawback ----

    function test_clawback_paysRecipientNotOwner() public {
        _setBurnFee(500, 10_000);
        uint256 value = mnft.valueOf(1);

        vm.expectEmit(true, true, true, false, address(mm));
        emit MembershipManager.NftClawedBack(holderA, 1, clawbackRecipient, 0, 0);
        _clawback(1, holderA);

        assertEq(eETHInstance.balanceOf(holderA), 0, "owner must not be paid");
        assertApproxEqAbs(eETHInstance.balanceOf(clawbackRecipient), value - 0.5 ether, 2, "recipient not paid");
        assertApproxEqAbs(eETHInstance.balanceOf(address(mm)), 10 ether - value + 0.5 ether, 2, "fee not retained");
        assertEq(mnft.balanceOf(holderA, 1), 0, "NFT not burned");
        (,,,,,, uint8 version) = mm.tokenData(1);
        assertEq(version, 0, "tokenData not cleared");
    }

    function test_clawback_onlyUpgradeTimelock() public {
        address[3] memory callers = [opsMultisig, holderA, owner];
        for (uint256 i = 0; i < callers.length; i++) {
            if (roleRegistryInstance.hasRole(roleRegistryInstance.UPGRADE_TIMELOCK_ROLE(), callers[i])) continue;
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyUpgradeTimelock.selector);
            mm.clawback(_ids(1), _owners(holderA), clawbackRecipient);
        }
    }

    function test_clawback_revertsForZeroRecipient() public {
        vm.prank(upgradeTimelock);
        vm.expectRevert(MembershipManager.AddressZero.selector);
        mm.clawback(_ids(1), _owners(holderA), address(0));
    }

    function test_clawback_revertsOnLengthMismatch() public {
        uint256[] memory ids = new uint256[](2);
        (ids[0], ids[1]) = (1, 2);

        vm.prank(upgradeTimelock);
        vm.expectRevert(MembershipManager.LengthMismatch.selector);
        mm.clawback(ids, _owners(holderA), clawbackRecipient);
    }

    function test_clawback_revertsForWrongOwner() public {
        vm.prank(upgradeTimelock);
        vm.expectRevert(MembershipManager.OnlyTokenOwner.selector);
        mm.clawback(_ids(1), _owners(holderB), clawbackRecipient);
    }

    function test_clawback_worksWhilePaused() public {
        _pause();
        uint256 value = mnft.valueOf(1);

        _clawback(1, holderA);

        assertApproxEqAbs(eETHInstance.balanceOf(clawbackRecipient), value, 2, "recipient not paid");
        assertEq(mnft.balanceOf(holderA, 1), 0, "NFT not burned");
    }

    function test_clawback_worksForBlacklistedHolder() public {
        _blacklist(holderA);
        uint256 value = mnft.valueOf(1);

        _clawback(1, holderA);

        assertApproxEqAbs(eETHInstance.balanceOf(clawbackRecipient), value, 2, "recipient not paid");
        assertEq(mnft.balanceOf(holderA, 1), 0, "NFT not burned");
    }

    // ---- sweep ----

    function test_sweepRemainingFunds_revertsWhileNftsRemain() public {
        _exit(1, holderA);

        vm.prank(opsMultisig);
        vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(treasuryRecipient);
    }

    function test_sweepRemainingFunds_afterExitAndClawback() public {
        _setBurnFee(500, 10_000);
        uint256 valueB = mnft.valueOf(2);
        _exit(1, holderA);
        _clawback(2, holderB);
        vm.deal(address(mm), 0.1 ether);
        uint256 eEthLeft = eETHInstance.balanceOf(address(mm));
        assertApproxEqAbs(eEthLeft, 1 ether, 2, "expected two retained fees");

        vm.prank(opsMultisig);
        mm.sweepRemainingFunds(treasuryRecipient);

        assertApproxEqAbs(eETHInstance.balanceOf(clawbackRecipient), valueB - 0.5 ether, 2, "clawback recipient not paid");
        assertApproxEqAbs(eETHInstance.balanceOf(treasuryRecipient), eEthLeft, 1, "eETH not swept");
        assertEq(treasuryRecipient.balance, 0.1 ether, "ETH not swept");
        assertEq(eETHInstance.shares(address(mm)), 0, "eETH left behind");
    }

    function test_sweepRemainingFunds_requiresOperatingMultisig() public {
        vm.prank(holderA);
        vm.expectRevert(RoleRegistry.OnlyOperatingMultisig.selector);
        mm.sweepRemainingFunds(treasuryRecipient);
    }

    function test_legacyUserExitsRemoved() public {
        vm.startPrank(holderA);
        (bool ok1, ) = address(mm).call(abi.encodeWithSignature("unwrapForEEthAndBurn(uint256)", 1));
        (bool ok2, ) = address(mm).call(abi.encodeWithSignature("requestWithdraw(uint256,uint256)", 1, 1 ether));
        (bool ok3, ) = address(mm).call(abi.encodeWithSignature("requestWithdrawAndBurn(uint256)", 1));
        (bool ok4, ) = address(mm).call(abi.encodeWithSignature("claim(uint256)", 1));
        (bool ok5, ) = address(mm).call(abi.encodeWithSignature("forceExit(uint256[],address[])", _ids(1), _owners(holderA)));
        vm.stopPrank();
        assertFalse(ok1 || ok2 || ok3 || ok4 || ok5, "a removed exit path still exists");
    }

    // ---- orphan vault shares (sweep must not be blocked by rounding dust) ----

    function test_sweepRemainingFunds_succeedsWithOrphanVaultShares() public {
        // A few wei of vault shares with no NFT, as historical withdrawals left behind
        mm.seedOrphan(0, 7, 7);
        _exit(1, holderA);
        _clawback(2, holderB);
        (, uint128 totalVaultShares) = mm.tierVaults(0);
        assertEq(totalVaultShares, 7, "orphan shares remain after every NFT exits");

        uint256 eEthLeft = eETHInstance.balanceOf(address(mm));
        vm.prank(opsMultisig);
        mm.sweepRemainingFunds(treasuryRecipient);
        assertApproxEqAbs(eETHInstance.balanceOf(treasuryRecipient), eEthLeft, 1, "eETH not swept");
    }

    function test_sweepRemainingFunds_revertsAboveOrphanBound() public {
        mm.seedOrphan(0, uint128(mm.MAX_ORPHAN_VAULT_SHARES()) + 1, 0);
        _exit(1, holderA);
        _exit(2, holderB);

        vm.prank(opsMultisig);
        vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(treasuryRecipient);
    }

    function test_sweepRemainingFunds_revertsWhileSmallestPossibleNftRemains() public {
        // The smallest live NFT on mainnet holds about 4.7e16 vault shares; one that size must still block the sweep
        mm.seedToken(3, 0, 4.7e16, 0);
        _giveNft(holderA, 3);
        _exit(1, holderA);
        _exit(2, holderB);

        vm.prank(opsMultisig);
        vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(treasuryRecipient);
    }

    function testFuzz_sweepRemainingFunds_orphanBound(uint128 orphan) public {
        uint256 maxOrphan = mm.MAX_ORPHAN_VAULT_SHARES();
        orphan = uint128(bound(orphan, 0, 2 * maxOrphan));
        mm.seedOrphan(0, orphan, 0);
        _exit(1, holderA);
        _clawback(2, holderB);

        vm.prank(opsMultisig);
        if (orphan > maxOrphan) vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(treasuryRecipient);
    }
}
