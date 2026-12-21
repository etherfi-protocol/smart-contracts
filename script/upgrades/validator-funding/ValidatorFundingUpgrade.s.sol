// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Script.sol";
import "forge-std/console2.sol";
import {Deployed} from "@scripts/deploys/Deployed.s.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {IEtherFiAdmin} from "@etherfi/oracle/interfaces/IEtherFiAdmin.sol";
import {LiquidityPool} from "@etherfi/core/LiquidityPool.sol";
import {ILiquidityPool} from "@etherfi/core/interfaces/ILiquidityPool.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {UUPSUpgradeable} from "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";

/// @notice Upgrade for per-validator funding amounts (PR 509).
///
/// Pause EtherFiOracle first and execute the last published report, so no report is in flight
/// across the change of report layout. Then two proposals:
/// 1. UPGRADE_TIMELOCK: upgrade EtherFiOracle, EtherFiAdmin, LiquidityPool and StakingManager in one
///    batch.
/// 2. OPERATING_TIMELOCK: bump the oracle consensus version to one above the live value, so reports
///    from nodes still on the old layout never count.
/// Then the operating multisig sets the daily funding cap directly. The cap is 0 after the
/// upgrade, which only means the oracle sends empty funding lists until this runs.
/// Unpause the oracle once the new oracle nodes are deployed.
/// Every constructor argument is read from the live proxy, so the new implementations keep the
/// deployed wiring.
contract ValidatorFundingUpgrade is Script, Deployed {
    /// Placeholder: the production daily cap is a decision for the protocol owners.
    uint256 public constant VALIDATOR_FUNDING_CAP_PER_DAY = 20_000 ether;

    struct Implementations {
        address oracle;
        address admin;
        address liquidityPool;
        address stakingManager;
    }

    struct Batch {
        address[] targets;
        uint256[] values;
        bytes[] data;
    }

    function run() external {
        vm.startBroadcast();
        Implementations memory impls = deployImplementations();
        vm.stopBroadcast();

        Batch memory upgrade = upgradeBatch(impls);
        Batch memory operating = operatingBatch();
        Batch memory multisig = multisigBatch();
        console2.log("EtherFiOracle impl ", impls.oracle);
        console2.log("EtherFiAdmin impl  ", impls.admin);
        console2.log("LiquidityPool impl ", impls.liquidityPool);
        console2.log("StakingManager impl", impls.stakingManager);
        _logBatch("UPGRADE_TIMELOCK batch", upgrade);
        _logBatch("OPERATING_TIMELOCK batch", operating);
        _logBatch("Operating multisig calls", multisig);
    }

    function deployImplementations() public returns (Implementations memory impls) {
        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        impls.oracle = address(
            new EtherFiOracle(oracle.minQuorumSize(), address(oracle.etherFiAdmin()), address(oracle.roleRegistry()))
        );
        impls.admin = _deployAdmin(EtherFiAdmin(ETHERFI_ADMIN));
        impls.liquidityPool = _deployLiquidityPool(LiquidityPool(payable(LIQUIDITY_POOL)));
        StakingManager sm = StakingManager(STAKING_MANAGER);
        impls.stakingManager = address(
            new StakingManager(
                sm.liquidityPool(),
                address(sm.etherFiNodesManager()),
                address(sm.depositContractEth2()),
                address(sm.auctionManager()),
                address(sm.etherFiNodeBeacon()),
                address(sm.roleRegistry())
            )
        );
    }

    function upgradeBatch(Implementations memory impls) public pure returns (Batch memory b) {
        b = _newBatch(4);
        (b.targets[0], b.data[0]) = (ETHERFI_ORACLE, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls.oracle)));
        (b.targets[1], b.data[1]) = (ETHERFI_ADMIN, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls.admin)));
        (b.targets[2], b.data[2]) = (LIQUIDITY_POOL, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls.liquidityPool)));
        (b.targets[3], b.data[3]) = (STAKING_MANAGER, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls.stakingManager)));
    }

    /// Reads the live consensus version, so build it right before proposing.
    function operatingBatch() public view returns (Batch memory b) {
        b = _newBatch(1);
        uint32 nextVersion = EtherFiOracle(ETHERFI_ORACLE).consensusVersion() + 1;
        (b.targets[0], b.data[0]) = (ETHERFI_ORACLE, abi.encodeCall(EtherFiOracle.setConsensusVersion, (nextVersion)));
    }

    /// Calls the operating multisig (ETHERFI_OPERATING_ADMIN) makes directly, with no timelock.
    function multisigBatch() public pure returns (Batch memory b) {
        b = _newBatch(1);
        (b.targets[0], b.data[0]) = (
            ETHERFI_ADMIN, abi.encodeCall(EtherFiAdmin.updateMaxValidatorFundingAmountPerDay, (VALIDATOR_FUNDING_CAP_PER_DAY))
        );
    }

    function _deployAdmin(EtherFiAdmin cur) internal returns (address) {
        IEtherFiAdmin.ConstructorAddresses memory addrs = IEtherFiAdmin.ConstructorAddresses({
            etherFiOracle: address(cur.etherFiOracle()),
            stakingManager: address(cur.stakingManager()),
            auctionManager: address(cur.auctionManager()),
            etherFiNodesManager: address(cur.etherFiNodesManager()),
            liquidityPool: address(cur.liquidityPool()),
            withdrawRequestNft: address(cur.withdrawRequestNft()),
            roleRegistry: address(cur.roleRegistry()),
            priorityWithdrawalQueue: address(cur.priorityWithdrawalQueue())
        });
        return address(
            new EtherFiAdmin(
                addrs,
                cur.maxAcceptableRebaseAprInBps(),
                cur.maxValidatorTaskBatchSize(),
                cur.staleOracleReportBlockWindow(),
                cur.maxAcceptableFinalizedWithdrawalAmountPerDay(),
                cur.maxNumberOfRequestsToFinalizePerReport()
            )
        );
    }

    function _deployLiquidityPool(LiquidityPool cur) internal returns (address) {
        return address(
            new LiquidityPool(
                ILiquidityPool.ConstructorAddresses({
                    stakingManager: address(cur.stakingManager()),
                    nodesManager: address(cur.nodesManager()),
                    eETH: address(cur.eETH()),
                    withdrawRequestNFT: address(cur.withdrawRequestNFT()),
                    liquifier: address(cur.liquifier()),
                    etherFiRedemptionManager: address(cur.etherFiRedemptionManager()),
                    roleRegistry: address(cur.roleRegistry()),
                    priorityWithdrawalQueue: address(cur.priorityWithdrawalQueue()),
                    blacklister: address(cur.blacklister()),
                    etherFiAdminContract: cur.etherFiAdminContract(),
                    membershipManager: cur.membershipManager()
                })
            )
        );
    }

    function _newBatch(uint256 n) internal pure returns (Batch memory b) {
        b.targets = new address[](n);
        b.values = new uint256[](n);
        b.data = new bytes[](n);
    }

    function _logBatch(string memory label, Batch memory b) internal pure {
        console2.log(label);
        for (uint256 i = 0; i < b.targets.length; i++) {
            console2.log("  target", b.targets[i]);
            console2.logBytes(b.data[i]);
        }
    }
}
