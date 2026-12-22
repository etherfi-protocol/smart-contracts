// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "@etherfi/archive/membership/MembershipManager.sol";
import "@etherfi/archive/membership/MembershipNFT.sol";
import "@etherfi/governance/Blacklister.sol";
import "@etherfi/utils/UUPSProxy.sol";

/// @notice Fork rehearsal of the membership wind-down.
///
/// Forks mainnet, upgrades the MembershipManager + MembershipNFT proxies in
/// place to the wind-down implementations, and then verifies that real holders
/// can exit with `unwrapForEEthAndBurn`: each NFT is burned and its eETH (minus
/// the burn fee) lands with the owner, with no LiquidityPool call.
///
/// Rebase routing is no longer a MembershipManager concern (EARN-1440 routes
/// rebase EtherFiAdmin → LiquidityPool directly); it is covered separately by
/// the EtherFiOracle `executeTasks` and LiquidityPool rebase tests.
///
/// Real on-chain owners are used for each test NFT (queried via the Alchemy
/// NFT API at the time this test was authored). Four NFTs are exercised:
///   - 6251: previously V0, migrated to V1 in the one-shot mainnet migration.
///   - 7500: born V1 (above the highest V0 id, 6251).
///   - 8500: born V1.
///   - 9900: born V1.
///
/// Run:
///   forge test --match-contract MembershipDeprecationUpgradeForkTest \
///     --fork-url $MAINNET_RPC_URL -vv
contract MembershipDeprecationUpgradeForkTest is Test {

    // Deployed proxies + infra
    address constant MM_PROXY        = 0x3d320286E014C3e1ce99Af6d6B00f0C1D63E3000;
    address constant MNFT_PROXY      = 0xb49e4420eA6e35F98060Cd133842DbeA9c27e479;
    address constant LIQUIDITY_POOL  = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address constant EETH            = 0x35fA164735182de50811E8e2E824cFb9B6118ac2;
    address constant ETHERFI_ADMIN   = 0x0EF8fa4760Db8f5Cd4d993f3e3416f30f942D705;
    address constant ROLE_REGISTRY   = 0x62247D29B4B9BECf4BB73E0c722cf6445cfC7cE9;
    // Existing owner / upgrade authority on the deployed pre-PR-420 proxies.
    // The deployed MM / MNFT still use OZ UUPS Ownable for upgrade auth; the
    // owner is the upgrade timelock (verified by querying `owner()` on chain).
    address constant UPGRADE_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;

    // Real fan NFTs + owners
    uint256 constant ID_MIGRATED_V0 = 6251;                                                  // was V0, migrated
    address constant OWNER_MIGRATED_V0 = 0x8a2855ed794d9cc1e39F04C0CF947212aFC0A079;

    uint256 constant ID_BORN_V1_A = 7500;                                                    // born V1
    address constant OWNER_BORN_V1_A = 0x277f5499b1dB94e215f24db590334cd488DF7d44;

    uint256 constant ID_BORN_V1_B = 8500;                                                    // born V1
    address constant OWNER_BORN_V1_B = 0xba3298c9FA06016073Fe967AB3F9D6705d96315B;

    uint256 constant ID_BORN_V1_C = 9900;                                                    // born V1
    address constant OWNER_BORN_V1_C = 0x8B3f14F0582FbF275BE87d265C931B4dfD5F13B7;

    /// @dev Pinned to 8 Nov 2026, when the holder snapshot above was taken; at the latest block token 8500 has
    ///      changed hands. Needs an archive RPC.
    uint256 constant FORK_BLOCK = 26_370_000;

    MembershipManager mm;
    MembershipNFT     mnft;

    function setUp() public {
        vm.selectFork(vm.createFork(vm.envString("MAINNET_RPC_URL"), FORK_BLOCK));

        mm   = MembershipManager(payable(MM_PROXY));
        mnft = MembershipNFT(MNFT_PROXY);

        // PR-420 introduces a Blacklister; on mainnet at the time this test was
        // written it has not been deployed yet, so we deploy a fresh empty one
        // (no users blacklisted) and wire it into the upgraded implementations.
        Blacklister blacklisterImpl = new Blacklister(ROLE_REGISTRY);
        UUPSProxy bproxy = new UUPSProxy(
            address(blacklisterImpl),
            abi.encodeWithSignature("initialize()")
        );
        address blacklister = address(bproxy);

        // Deploy new implementations + UUPS-upgrade both proxies.
        MembershipManager newMmImpl = new MembershipManager(
            EETH,
            LIQUIDITY_POOL,
            MNFT_PROXY,
            ROLE_REGISTRY,
            blacklister
        );
        MembershipNFT newMnftImpl = new MembershipNFT(
            LIQUIDITY_POOL,
            MM_PROXY,
            ROLE_REGISTRY,
            blacklister
        );

        // The pre-PR-420 deployed proxies use OZ Ownable for _authorizeUpgrade.
        // owner() == UPGRADE_TIMELOCK, so pranking as the timelock works for
        // this one-shot upgrade-from-old-impl call.
        vm.startPrank(UPGRADE_TIMELOCK);
        IUUPS(MM_PROXY).upgradeTo(address(newMmImpl));
        IUUPS(MNFT_PROXY).upgradeTo(address(newMnftImpl));
        vm.stopPrank();

        // Sanity: getImplementation() now points at the freshly-deployed code.
        assertEq(mm.getImplementation(), address(newMmImpl), "MM impl not upgraded");
        assertEq(mnft.getImplementation(), address(newMnftImpl), "MNFT impl not upgraded");
    }

    function test_unwrapForEEthAndBurn_realHolders() public {
        uint256[] memory ids = new uint256[](4);
        address[] memory owners = new address[](4);
        (ids[0], owners[0]) = (ID_MIGRATED_V0, OWNER_MIGRATED_V0);
        (ids[1], owners[1]) = (ID_BORN_V1_A, OWNER_BORN_V1_A);
        (ids[2], owners[2]) = (ID_BORN_V1_B, OWNER_BORN_V1_B);
        (ids[3], owners[3]) = (ID_BORN_V1_C, OWNER_BORN_V1_C);

        IERC1155Like nft = IERC1155Like(MNFT_PROXY);
        IERC20Like eeth = IERC20Like(EETH);
        (, uint256 burnFeeAmount,) = mm.getFees();

        for (uint256 i = 0; i < 4; i++) {
            assertEq(nft.balanceOf(owners[i], ids[i]), 1, "owner no longer holds NFT");
            uint256 value = mnft.valueOf(ids[i]);
            uint256 fee = mm.hasMetBurnFeeWaiverPeriod(ids[i]) ? 0 : (burnFeeAmount < value ? burnFeeAmount : value);
            uint256 expected = value - fee;
            uint256 before = eeth.balanceOf(owners[i]);

            uint256[] memory one = new uint256[](1);
            one[0] = ids[i];
            vm.prank(owners[i]);
            mm.unwrapForEEthAndBurn(one);

            assertEq(nft.balanceOf(owners[i], ids[i]), 0, "NFT not burned");
            (, , , , , , uint8 version) = mm.tokenData(ids[i]);
            assertEq(version, 0, "tokenData not cleared");
            assertApproxEqAbs(eeth.balanceOf(owners[i]) - before, expected, 2, "owner payout mismatch");
            emit log_named_uint("unwrapForEEthAndBurn tokenId", ids[i]);
            emit log_named_uint("unwrapForEEthAndBurn eETH paid (wei)", expected);
        }
    }

    function test_sweepRemainingFunds_revertsWhileHoldersRemain() public {
        vm.prank(_operatingMultisigHolder());
        vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(address(0xdead));
    }

    // ----- helpers -----

    function _operatingMultisigHolder() internal returns (address holder) {
        holder = makeAddr("operatingMultisig");
        IRoleRegistryLike registry = IRoleRegistryLike(ROLE_REGISTRY);
        bytes32 role = registry.OPERATION_MULTISIG_ROLE();
        vm.prank(registry.owner());
        registry.grantRole(role, holder);
    }
}

interface IRoleRegistryLike {
    function owner() external view returns (address);
    function OPERATION_MULTISIG_ROLE() external view returns (bytes32);
    function UPGRADE_TIMELOCK_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
}

interface IUUPS {
    function upgradeTo(address newImplementation) external;
}

interface IERC1155Like {
    function balanceOf(address account, uint256 id) external view returns (uint256);
}

interface IERC20Like {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Full membership wind-down on a mainnet fork: upgrade, exit every live NFT, then sweep.
/// @dev Most holders exit themselves; the NFTs of every fourth owner (by first appearance in the fixture) are
///      clawed back by the upgrade timelock instead, as for holders who lost their keys.
/// @dev Pinned to block 26,679,155 (21 Dec 2026). test/fixtures/membership-live-nfts.json lists the 1,353 NFTs live
///      at that block, rebuilt from every MembershipNFT transfer log since deployment. Old withdrawals left a few
///      thousand wei of orphan vault shares in each tier, so the sweep must tolerate them. Needs an archive RPC.
contract MembershipWindDownForkTest is Test {
    address constant MM_PROXY       = 0x3d320286E014C3e1ce99Af6d6B00f0C1D63E3000;
    address constant MNFT_PROXY     = 0xb49e4420eA6e35F98060Cd133842DbeA9c27e479;
    address constant LIQUIDITY_POOL = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address constant EETH           = 0x35fA164735182de50811E8e2E824cFb9B6118ac2;
    address constant ROLE_REGISTRY  = 0x62247D29B4B9BECf4BB73E0c722cf6445cfC7cE9;
    address constant UPGRADE_TIMELOCK = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    uint256 constant FORK_BLOCK = 26_679_155;
    uint256 constant BATCH = 100;

    MembershipManager mm;
    uint256[] ids;
    address[] owners;
    address[] uniqueOwners;
    mapping(address => uint256[]) idsOf;

    function setUp() public {
        vm.selectFork(vm.createFork(vm.envString("MAINNET_RPC_URL"), FORK_BLOCK));
        mm = MembershipManager(payable(MM_PROXY));

        Blacklister blacklisterImpl = new Blacklister(ROLE_REGISTRY);
        address blacklister = address(new UUPSProxy(address(blacklisterImpl), abi.encodeWithSignature("initialize()")));
        MembershipManager newMmImpl = new MembershipManager(EETH, LIQUIDITY_POOL, MNFT_PROXY, ROLE_REGISTRY, blacklister);
        MembershipNFT newMnftImpl = new MembershipNFT(LIQUIDITY_POOL, MM_PROXY, ROLE_REGISTRY, blacklister);
        vm.startPrank(UPGRADE_TIMELOCK);
        IUUPS(MM_PROXY).upgradeTo(address(newMmImpl));
        IUUPS(MNFT_PROXY).upgradeTo(address(newMnftImpl));
        vm.stopPrank();

        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/membership-live-nfts.json"));
        ids = vm.parseJsonUintArray(json, ".ids");
        owners = vm.parseJsonAddressArray(json, ".owners");
    }

    function _opsMultisig() internal returns (address holder) {
        holder = makeAddr("operatingMultisig");
        IRoleRegistryLike registry = IRoleRegistryLike(ROLE_REGISTRY);
        bytes32 role = registry.OPERATION_MULTISIG_ROLE();
        address registryOwner = registry.owner();
        vm.prank(registryOwner);
        registry.grantRole(role, holder);
    }

    function _upgradeTimelock() internal returns (address) {
        IRoleRegistryLike registry = IRoleRegistryLike(ROLE_REGISTRY);
        bytes32 role = registry.UPGRADE_TIMELOCK_ROLE();
        if (!registry.hasRole(role, UPGRADE_TIMELOCK)) {
            address registryOwner = registry.owner();
            vm.prank(registryOwner);
            registry.grantRole(role, UPGRADE_TIMELOCK);
        }
        return UPGRADE_TIMELOCK;
    }

    /// @dev Groups the fixture by owner so an owner with several NFTs exits them in one call. Every fourth owner's
    ///      NFTs are clawed back by the upgrade timelock in batches; every other owner exits themselves.
    function _exitAll(address clawbackRecipient) internal returns (uint256 selfExited, uint256 clawedBack) {
        for (uint256 i = 0; i < ids.length; i++) {
            if (idsOf[owners[i]].length == 0) uniqueOwners.push(owners[i]);
            idsOf[owners[i]].push(ids[i]);
        }

        uint256[] memory clawIds = new uint256[](ids.length);
        address[] memory clawOwners = new address[](ids.length);
        for (uint256 o = 0; o < uniqueOwners.length; o++) {
            address holder = uniqueOwners[o];
            uint256[] memory held = idsOf[holder];
            if (o % 4 == 0) {
                for (uint256 k = 0; k < held.length; k++) {
                    (clawIds[clawedBack], clawOwners[clawedBack]) = (held[k], holder);
                    clawedBack++;
                }
            } else {
                vm.prank(holder);
                mm.unwrapForEEthAndBurn(held);
                selfExited += held.length;
            }
        }

        address timelock = _upgradeTimelock();
        for (uint256 start = 0; start < clawedBack; start += BATCH) {
            uint256 end = start + BATCH > clawedBack ? clawedBack : start + BATCH;
            uint256[] memory batchIds = new uint256[](end - start);
            address[] memory batchOwners = new address[](end - start);
            for (uint256 i = start; i < end; i++) {
                batchIds[i - start] = clawIds[i];
                batchOwners[i - start] = clawOwners[i];
            }
            vm.prank(timelock);
            mm.clawback(batchIds, batchOwners, clawbackRecipient);
        }
    }

    function test_fork_windDown_exitAndClawbackAllThenSweep() public {
        assertEq(ids.length, 1353, "fixture size");
        address ops = _opsMultisig();
        // makeAddr("treasury") has code on mainnet (it forwards ETH on), so use a label with no code
        address treasury = makeAddr("membershipSweepRecipient");
        assertEq(treasury.code.length, 0, "recipient must be an EOA on the fork");
        address clawbackRecipient = makeAddr("membershipClawbackRecipient");
        uint256 clawbackBefore = IERC20Like(EETH).balanceOf(clawbackRecipient);

        (uint256 selfExited, uint256 clawedBack) = _exitAll(clawbackRecipient);
        assertEq(selfExited + clawedBack, ids.length, "not every NFT exited");
        assertGt(selfExited, 0, "expected self exits");
        assertGt(clawedBack, 0, "expected clawbacks");
        assertGt(IERC20Like(EETH).balanceOf(clawbackRecipient), clawbackBefore, "clawback recipient not paid");
        emit log_named_uint("self-exited NFTs", selfExited);
        emit log_named_uint("clawed-back NFTs", clawedBack);

        IERC1155Like nft = IERC1155Like(MNFT_PROXY);
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(nft.balanceOf(owners[i], ids[i]), 0, "NFT not burned");
        }

        // Every tier keeps orphan vault shares: above zero, within the bound
        uint256 maxOrphan = mm.MAX_ORPHAN_VAULT_SHARES();
        for (uint256 t = 0; t < 4; t++) {
            (, uint128 totalVaultShares) = mm.tierVaults(t);
            assertGt(totalVaultShares, 0, "expected orphan shares");
            assertLe(totalVaultShares, maxOrphan, "orphan shares above the bound");
        }

        uint256 eEthLeft = IERC20Like(EETH).balanceOf(MM_PROXY);
        uint256 ethLeft = MM_PROXY.balance;
        vm.prank(ops);
        mm.sweepRemainingFunds(treasury);

        assertApproxEqAbs(IERC20Like(EETH).balanceOf(treasury), eEthLeft, 2, "eETH not swept");
        assertEq(treasury.balance, ethLeft, "ETH not swept");
        assertLe(IERC20Like(EETH).balanceOf(MM_PROXY), 1, "eETH left behind");
        emit log_named_uint("swept eETH (wei)", eEthLeft);
        emit log_named_uint("swept ETH (wei)", ethLeft);
    }

    function test_fork_windDown_sweepBlockedWhileOneNftRemains() public {
        address ops = _opsMultisig();
        ids.pop();
        owners.pop();
        _exitAll(makeAddr("membershipClawbackRecipient"));

        vm.prank(ops);
        vm.expectRevert(MembershipManager.TierVaultsNotEmpty.selector);
        mm.sweepRemainingFunds(makeAddr("membershipSweepRecipient"));
    }
}
