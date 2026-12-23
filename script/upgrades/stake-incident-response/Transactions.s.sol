// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Script.sol";
import {UUPSUpgradeable} from "@openzeppelin-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RoleRegistry} from "@etherfi/governance/RoleRegistry.sol";
import {Liquifier} from "@etherfi/deposits/Liquifier.sol";
import {LiquifierStuckWithdrawalRecovery} from "@etherfi/deposits/LiquifierStuckWithdrawalRecovery.sol";
import {EtherFiOracle} from "@etherfi/oracle/EtherFiOracle.sol";
import {EtherFiAdmin} from "@etherfi/oracle/EtherFiAdmin.sol";
import {EtherFiRedemptionManager} from "@etherfi/withdrawals/EtherFiRedemptionManager.sol";
import {PausableUntil} from "@etherfi/governance/utils/PausableUntil.sol";
import {IDelegationManager} from "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import {StuckWithdrawals} from "@scripts/upgrades/liquifier-stuck-withdrawal-recovery/StuckWithdrawals.sol";

import {StakeIncidentResponseParams} from "./Params.s.sol";

interface IDelegationManagerPending {
    function pendingWithdrawals(bytes32 withdrawalRoot) external view returns (bool);
}

/**
 * Stake incident-response upgrade: every governance transaction, in execution order.
 *
 * Reads deployments.json (written by Deploy.s.sol), checks every implementation address against
 * the CREATE2 address of this build with the live constructor arguments, builds the batches below,
 * rehearses all of them on the fork in order, checks the end state, and only then writes the Safe
 * Transaction Builder JSON files.
 *
 *  # | File                                  | Signer (Safe)                       | Contents
 *  1 | upgrade_schedule.json                 | ETHERFI_UPGRADE_ADMIN (6/10)        | scheduleBatch on UPGRADE_TIMELOCK (10 days)
 *    | ops_schedule.json                     | ETHERFI_OPERATING_ADMIN (4/7)       | scheduleBatch on OPERATING_TIMELOCK (2 days)
 *    | liquifier_recovery_schedule.json      | ETHERFI_UPGRADE_ADMIN               | only if SEPARATE_LIQUIFIER_RECOVERY_BATCH
 *  2 | pre_upgrade_multisig.json             | ETHERFI_OPERATING_ADMIN             | pause EtherFiOracle, invalidate listed approval tasks
 *  3 | upgrade_execute.json                  | ETHERFI_UPGRADE_ADMIN               | role changes, every upgradeTo, Liquifier recovery
 *    | liquifier_recovery_execute.json       | ETHERFI_UPGRADE_ADMIN               | only if SEPARATE_LIQUIFIER_RECOVERY_BATCH
 *  4 | ops_execute.json                      | ETHERFI_OPERATING_ADMIN             | oracle pause duration, consensus version + 1, ...
 *  5 | post_upgrade_multisig.json            | ETHERFI_OPERATING_ADMIN             | Curve quoting on, validator funding cap, ...
 *  6 | liquid_refer_upgrade.json             | LIQUID_REFER_OWNER (4/7)            | LiquidRefer.upgradeTo (live impl is owner-gated)
 *  7 | oracle_unpause.json                   | a SUPER_GUARDIAN_ROLE Safe          | EtherFiOracle.unpause, after etherfi-oracle-node #396 ships
 *
 * The operating batch can only execute after the upgrade batch: it calls
 * EtherFiOracle.setPauseUntilDuration, which the live oracle does not have.
 *
 * Usage (after Deploy.s.sol has written deployments.json; add DEPLOY_ON_FORK=true for a dry run
 * before the implementations exist on mainnet):
 *   ON_CALL_SAFE=0x... forge script \
 *       script/upgrades/stake-incident-response/Transactions.s.sol:StakeIncidentResponseTransactions \
 *       --fork-url $MAINNET_RPC_URL -vvv
 */
contract StakeIncidentResponseTransactions is StakeIncidentResponseParams {
    struct Batch {
        string label;
        address safe; // the Safe that signs (proposer for timelock batches)
        address timelock; // address(0) for direct Safe calls
        uint256 delay;
        bytes32 salt;
        address[] targets;
        uint256[] values;
        bytes[] data;
    }

    struct Plan {
        Batch preUpgradeMultisig;
        Batch upgrade;
        Batch liquifierRecovery; // empty unless SEPARATE_LIQUIFIER_RECOVERY_BATCH
        Batch operating;
        Batch postUpgradeMultisig;
        Batch liquidRefer;
        Batch oracleUnpause;
    }

    struct Expected {
        uint32 consensusVersion;
    }

    IDelegationManagerPending internal constant DM_PENDING =
        IDelegationManagerPending(0x39053D51B77DC0d36036Fc1fCc8Cb819df8Ef37A);

    function run() public {
        address onCallSafe = vm.envOr("ON_CALL_SAFE", ON_CALL_SAFE);
        require(onCallSafe != address(0), "set ON_CALL_SAFE (Params.s.sol or env) before building the batches");

        address[21] memory impls = readDeployments();
        // Dry run before the real deploy: DEPLOY_ON_FORK=true deploys the missing implementations
        // on the fork through the same factory and salt, so their addresses match deployments.json.
        if (vm.envOr("DEPLOY_ON_FORK", false)) {
            for (uint256 i = 0; i < IMPL_COUNT; i++) {
                if (impls[i].code.length == 0) FACTORY.deploy(initCode(Impl(i)), DEPLOY_SALT);
            }
        }
        verifyImplementations(impls);
        logLiveState();

        Plan memory plan = buildPlan(impls, onCallSafe);
        Expected memory exp = Expected({consensusVersion: EtherFiOracle(ETHERFI_ORACLE).consensusVersion() + 1});

        rehearse(plan);
        verifyEndState(impls, onCallSafe, exp);

        _writePlan(plan);
    }

    // =====================================================================================
    // ================================ PRE-CHECKS =========================================
    // =====================================================================================

    /// Each deployed address must equal the CREATE2 address of this build's initcode with the live
    /// constructor arguments, so the code behind it is exactly what this commit compiles to.
    function verifyImplementations(address[21] memory impls) public view {
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            Impl id = Impl(i);
            require(impls[i].code.length > 0, string.concat("no code: ", implName(id)));
            require(impls[i] == predictedAddress(id), string.concat("not this build: ", implName(id)));
            require(FACTORY.verify(impls[i], DEPLOY_SALT, initCode(id)), string.concat("factory check: ", implName(id)));
        }
        console2.log("[OK] all 21 implementations match this build and the live constructor arguments");
    }

    /// Prints the live facts the rollout depends on. Warnings here need a human decision.
    function logLiveState() public view {
        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        EtherFiAdmin admin = EtherFiAdmin(ETHERFI_ADMIN);
        console2.log("Oracle consensusVersion:", oracle.consensusVersion());
        console2.log("Oracle paused:", oracle.paused());
        if (oracle.lastPublishedReportRefSlot() != admin.lastHandledReportRefSlot()) {
            console2.log("WARNING: a published report is not executed yet; run EtherFiAdmin.executeTasks before pausing the oracle");
        }
        address[] memory sg = RoleRegistry(ROLE_REGISTRY).roleHolders(SUPER_GUARDIAN_ROLE);
        console2.log("SUPER_GUARDIAN_ROLE holders now:", sg.length);
        for (uint256 i = 0; i < sg.length; i++) console2.log("  ", sg[i]);
        console2.log("Upgrade timelock minDelay:", TimelockController(payable(UPGRADE_TIMELOCK)).getMinDelay());
        console2.log("Operating timelock minDelay:", TimelockController(payable(OPERATING_TIMELOCK)).getMinDelay());
    }

    // =====================================================================================
    // ================================ BATCH BUILDERS =====================================
    // =====================================================================================

    function buildPlan(address[21] memory impls, address onCallSafe) public view returns (Plan memory plan) {
        plan.preUpgradeMultisig = preUpgradeMultisigBatch();
        plan.upgrade = upgradeTimelockBatch(impls, onCallSafe);
        plan.liquifierRecovery = liquifierRecoveryBatch(impls);
        plan.operating = operatingTimelockBatch();
        plan.postUpgradeMultisig = postUpgradeMultisigBatch();
        plan.liquidRefer = liquidReferBatch(impls);
        plan.oracleUnpause = oracleUnpauseBatch(onCallSafe);
    }

    /// (a) Operating multisig, instant, right before the upgrade executes (#509 rollout step 1).
    /// Pauses the oracle so no report is in flight across the report layout change, and
    /// invalidates the listed pre-upgrade approval tasks with the live (old) signature.
    function preUpgradeMultisigBatch() public pure returns (Batch memory b) {
        PendingApprovalTask[] memory tasks = pendingApprovalTasksToInvalidate();
        b = _newBatch("Pre-upgrade operating multisig", ETHERFI_OPERATING_ADMIN, address(0), 0, bytes32(0), 1 + tasks.length);
        uint256 n;
        n = _push(b, n, ETHERFI_ORACLE, abi.encodeWithSignature("pause()"));
        for (uint256 i = 0; i < tasks.length; i++) {
            n = _push(
                b,
                n,
                ETHERFI_ADMIN,
                abi.encodeWithSignature("invalidateValidatorApprovalTask(bytes32,uint256[])", tasks[i].reportHash, tasks[i].validators)
            );
        }
    }

    /// (b) UPGRADE_TIMELOCK batch. The registry owner is the upgrade timelock, so the
    /// SUPER_GUARDIAN_ROLE changes ride here too. Every live implementation gates upgradeTo with
    /// onlyUpgradeTimelock.
    function upgradeTimelockBatch(address[21] memory impls, address onCallSafe) public view returns (Batch memory b) {
        require(onCallSafe != address(0), "on-call Safe unset");
        b = _newBatch(
            "Upgrade timelock batch",
            ETHERFI_UPGRADE_ADMIN,
            UPGRADE_TIMELOCK,
            TimelockController(payable(UPGRADE_TIMELOCK)).getMinDelay(),
            UPGRADE_BATCH_SALT,
            40
        );
        uint256 n;

        // Role changes first (#503 rollout step 1).
        n = _push(b, n, ROLE_REGISTRY, abi.encodeCall(RoleRegistry.grantRole, (SUPER_GUARDIAN_ROLE, onCallSafe)));
        if (REVOKE_EXEC_GUARDIAN_SUPER_GUARDIAN) {
            n = _push(b, n, ROLE_REGISTRY, abi.encodeCall(RoleRegistry.revokeRole, (SUPER_GUARDIAN_ROLE, EXEC_GUARDIAN_SAFE)));
        }
        if (REVOKE_OPERATING_MULTISIG_SUPER_GUARDIAN) {
            n = _push(b, n, ROLE_REGISTRY, abi.encodeCall(RoleRegistry.revokeRole, (SUPER_GUARDIAN_ROLE, ETHERFI_OPERATING_ADMIN)));
        }

        // Every plain upgradeTo. Blacklister is first and shares the batch with eETH and weETH,
        // whose seizeBlacklistedFunds calls Blacklister.isBlacklisted. LiquidityPool and
        // WeETHWithdrawAdapter share the batch (#513, #521).
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            Impl id = Impl(i);
            if (id == Impl.LIQUIFIER || id == Impl.LIQUIFIER_RECOVERY || id == Impl.LIQUID_REFER_IMPL) continue;
            n = _push(b, n, proxyOf(id), abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls[i])));
        }

        if (!SEPARATE_LIQUIFIER_RECOVERY_BATCH) n = _appendLiquifierCalls(b, n, impls);
        _shrink(b, n);
    }

    /// Only used when SEPARATE_LIQUIFIER_RECOVERY_BATCH is true; otherwise returns an empty batch.
    function liquifierRecoveryBatch(address[21] memory impls) public view returns (Batch memory b) {
        if (!SEPARATE_LIQUIFIER_RECOVERY_BATCH) return b;
        b = _newBatch(
            "Liquifier recovery batch",
            ETHERFI_UPGRADE_ADMIN,
            UPGRADE_TIMELOCK,
            TimelockController(payable(UPGRADE_TIMELOCK)).getMinDelay(),
            RECOVERY_BATCH_SALT,
            2
        );
        _shrink(b, _appendLiquifierCalls(b, 0, impls));
    }

    /// #508: recover the 32 stuck withdrawals through the one-shot implementation, then install the
    /// final Liquifier implementation in the same transaction.
    function _appendLiquifierCalls(Batch memory b, uint256 n, address[21] memory impls) internal view returns (uint256) {
        (IDelegationManager.Withdrawal[] memory w, IERC20[][] memory tokens) = stuckWithdrawals();
        n = _push(
            b,
            n,
            LIQUIFIER,
            abi.encodeCall(
                UUPSUpgradeable.upgradeToAndCall,
                (
                    impls[uint256(Impl.LIQUIFIER_RECOVERY)],
                    abi.encodeCall(LiquifierStuckWithdrawalRecovery.recoverStuckWithdrawals, (w, tokens))
                )
            )
        );
        return _push(b, n, LIQUIFIER, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls[uint256(Impl.LIQUIFIER)])));
    }

    function stuckWithdrawals() public view returns (IDelegationManager.Withdrawal[] memory w, IERC20[][] memory tokens) {
        (w,) = StuckWithdrawals.all();
        tokens = new IERC20[][](w.length);
        for (uint256 i = 0; i < w.length; i++) {
            tokens[i] = new IERC20[](1);
            tokens[i][0] = w[i].strategies[0].underlyingToken();
        }
    }

    /// (c) OPERATING_TIMELOCK batch. Every call is onlyOperatingTimelock (setPauseUntilDuration,
    /// setConsensusVersion) or a loosening that _onlyLimitChange routes to the timelock.
    /// Built from live state: rebuild it right before proposing.
    function operatingTimelockBatch() public view returns (Batch memory b) {
        address[] memory par = stEthParDepositors();
        CustomStEthFee[] memory fees = customStEthFees();
        b = _newBatch(
            "Operating timelock batch",
            ETHERFI_OPERATING_ADMIN,
            OPERATING_TIMELOCK,
            TimelockController(payable(OPERATING_TIMELOCK)).getMinDelay(),
            OPERATING_BATCH_SALT,
            15 + par.length + fees.length
        );
        uint256 n;

        // Oracle timed pause duration (#503 change 3). The oracle has no PausableUntil before the
        // upgrade, so this call also pins the batch after the upgrade batch.
        n = _push(b, n, ETHERFI_ORACLE, abi.encodeCall(PausableUntil.setPauseUntilDuration, (ORACLE_PAUSE_UNTIL_DURATION)));
        n = _pushPauseDurationIfChanged(b, n, EETH, PAUSE_UNTIL_EETH);
        n = _pushPauseDurationIfChanged(b, n, WEETH, PAUSE_UNTIL_WEETH);
        n = _pushPauseDurationIfChanged(b, n, LIQUIDITY_POOL, PAUSE_UNTIL_LIQUIDITY_POOL);
        n = _pushPauseDurationIfChanged(b, n, LIQUIFIER, PAUSE_UNTIL_LIQUIFIER);
        n = _pushPauseDurationIfChanged(b, n, ETHERFI_RESTAKER, PAUSE_UNTIL_ETHERFI_RESTAKER);
        n = _pushPauseDurationIfChanged(b, n, CUMULATIVE_MERKLE_REWARDS_DISTRIBUTOR, PAUSE_UNTIL_CUMULATIVE_MERKLE_REWARDS);
        n = _pushPauseDurationIfChanged(b, n, WITHDRAW_REQUEST_NFT, PAUSE_UNTIL_WITHDRAW_REQUEST_NFT);
        n = _pushPauseDurationIfChanged(b, n, ETHERFI_REDEMPTION_MANAGER, PAUSE_UNTIL_REDEMPTION_MANAGER);
        n = _pushPauseDurationIfChanged(b, n, PRIORITY_WITHDRAWAL_QUEUE, PAUSE_UNTIL_PRIORITY_WITHDRAWAL_QUEUE);
        n = _pushPauseDurationIfChanged(b, n, WEETH_WITHDRAW_ADAPTER, PAUSE_UNTIL_WEETH_WITHDRAW_ADAPTER);
        n = _pushPauseDurationIfChanged(b, n, AUCTION_MANAGER, PAUSE_UNTIL_AUCTION_MANAGER);
        n = _pushPauseDurationIfChanged(b, n, ETHERFI_NODES_MANAGER, PAUSE_UNTIL_ETHERFI_NODES_MANAGER);

        // #509: reports from nodes still on the old layout must never count.
        uint32 nextVersion = EtherFiOracle(ETHERFI_ORACLE).consensusVersion() + 1;
        n = _push(b, n, ETHERFI_ORACLE, abi.encodeCall(EtherFiOracle.setConsensusVersion, (nextVersion)));

        // #519: adding a 1:1 stETH depositor loosens, so it needs the timelock.
        for (uint256 i = 0; i < par.length; i++) {
            n = _push(b, n, LIQUIFIER, abi.encodeCall(Liquifier.setStEthParDepositor, (par[i], true)));
        }
        // #518: a custom fee below the default loosens.
        uint256 defaultFee = _defaultStEthExitFeeBps();
        for (uint256 i = 0; i < fees.length; i++) {
            if (fees[i].feeInBps < defaultFee) {
                n = _push(
                    b, n, ETHERFI_REDEMPTION_MANAGER, abi.encodeCall(EtherFiRedemptionManager.setCustomStEthFee, (fees[i].account, fees[i].feeInBps))
                );
            }
        }
        _shrink(b, n);
    }

    /// (d) Operating multisig, instant, after both timelock batches. Each call is
    /// onlyOperatingMultisig on the new implementations, or a tightening.
    function postUpgradeMultisigBatch() public view returns (Batch memory b) {
        CustomStEthFee[] memory fees = customStEthFees();
        b = _newBatch("Post-upgrade operating multisig", ETHERFI_OPERATING_ADMIN, address(0), 0, bytes32(0), 2 + fees.length);
        uint256 n;
        n = _push(b, n, LIQUIFIER, abi.encodeCall(Liquifier.updateQuoteStEthWithCurve, (QUOTE_STETH_WITH_CURVE)));
        n = _push(
            b, n, ETHERFI_ADMIN, abi.encodeCall(EtherFiAdmin.updateMaxValidatorFundingAmountPerDay, (VALIDATOR_FUNDING_CAP_PER_DAY))
        );
        uint256 defaultFee = _defaultStEthExitFeeBps();
        for (uint256 i = 0; i < fees.length; i++) {
            if (fees[i].feeInBps >= defaultFee) {
                n = _push(
                    b, n, ETHERFI_REDEMPTION_MANAGER, abi.encodeCall(EtherFiRedemptionManager.setCustomStEthFee, (fees[i].account, fees[i].feeInBps))
                );
            }
        }
        _shrink(b, n);
    }

    /// (e) LiquidRefer owner Safe. The live implementation only accepts its owner; after this call
    /// only the upgrade timelock can upgrade LiquidRefer (#514).
    function liquidReferBatch(address[21] memory impls) public pure returns (Batch memory b) {
        b = _newBatch("LiquidRefer owner upgrade", LIQUID_REFER_OWNER, address(0), 0, bytes32(0), 1);
        _push(b, 0, LIQUID_REFER, abi.encodeCall(UUPSUpgradeable.upgradeTo, (impls[uint256(Impl.LIQUID_REFER_IMPL)])));
    }

    /// Unpause the oracle once etherfi-oracle-node #396 runs on every committee node. unpause is
    /// onlySuperGuardian after the upgrade.
    function oracleUnpauseBatch(address onCallSafe) public pure returns (Batch memory b) {
        address signer = REVOKE_OPERATING_MULTISIG_SUPER_GUARDIAN ? onCallSafe : ETHERFI_OPERATING_ADMIN;
        b = _newBatch("Oracle unpause", signer, address(0), 0, bytes32(0), 1);
        _push(b, 0, ETHERFI_ORACLE, abi.encodeWithSignature("unpause()"));
    }

    function _defaultStEthExitFeeBps() internal view returns (uint256 fee) {
        (, , fee,) = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER)).tokenToRedemptionInfo(STETH);
    }

    function _pushPauseDurationIfChanged(Batch memory b, uint256 n, address proxy, uint256 target)
        internal
        view
        returns (uint256)
    {
        (bool ok, bytes memory ret) = proxy.staticcall(abi.encodeWithSignature("pauseUntilDuration()"));
        uint256 live = ok && ret.length == 32 ? abi.decode(ret, (uint256)) : 0;
        if (live == target) return n;
        return _push(b, n, proxy, abi.encodeCall(PausableUntil.setPauseUntilDuration, (target)));
    }

    // =====================================================================================
    // ================================ REHEARSAL ==========================================
    // =====================================================================================

    /// Runs the whole plan on the current fork in execution order. Timelock batches are scheduled
    /// by their proposer Safe, the delay is waited out, then the same Safe executes.
    function rehearse(Plan memory plan) public {
        scheduleTimelock(plan.upgrade);
        scheduleTimelock(plan.liquifierRecovery);
        scheduleTimelock(plan.operating);
        vm.warp(block.timestamp + plan.upgrade.delay + 1);

        callAsSafe(plan.preUpgradeMultisig);
        executeTimelock(plan.upgrade);
        executeTimelock(plan.liquifierRecovery);
        executeTimelock(plan.operating);
        callAsSafe(plan.postUpgradeMultisig);
        callAsSafe(plan.liquidRefer);
        callAsSafe(plan.oracleUnpause);
        console2.log("[OK] every batch executed on the fork");
    }

    function scheduleTimelock(Batch memory b) public {
        if (b.targets.length == 0) return;
        vm.prank(b.safe);
        TimelockController(payable(b.timelock)).scheduleBatch(b.targets, b.values, b.data, bytes32(0), b.salt, b.delay);
    }

    function executeTimelock(Batch memory b) public {
        if (b.targets.length == 0) return;
        vm.prank(b.safe);
        TimelockController(payable(b.timelock)).executeBatch(b.targets, b.values, b.data, bytes32(0), b.salt);
    }

    function callAsSafe(Batch memory b) public {
        for (uint256 i = 0; i < b.targets.length; i++) {
            vm.prank(b.safe);
            (bool ok, bytes memory ret) = b.targets[i].call{value: b.values[i]}(b.data[i]);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    // =====================================================================================
    // ================================ END STATE ==========================================
    // =====================================================================================

    function verifyEndState(address[21] memory impls, address onCallSafe, Expected memory exp) public view {
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            Impl id = Impl(i);
            if (id == Impl.LIQUIFIER_RECOVERY) continue;
            require(getImplementation(proxyOf(id)) == impls[i], string.concat("implementation slot: ", implName(id)));
        }

        RoleRegistry rr = RoleRegistry(ROLE_REGISTRY);
        require(rr.hasRole(SUPER_GUARDIAN_ROLE, onCallSafe), "on-call Safe is not a super guardian");
        require(
            rr.hasRole(SUPER_GUARDIAN_ROLE, EXEC_GUARDIAN_SAFE) != REVOKE_EXEC_GUARDIAN_SUPER_GUARDIAN,
            "exec guardian super guardian state"
        );
        require(
            rr.hasRole(SUPER_GUARDIAN_ROLE, ETHERFI_OPERATING_ADMIN) != REVOKE_OPERATING_MULTISIG_SUPER_GUARDIAN,
            "operating multisig super guardian state"
        );

        EtherFiOracle oracle = EtherFiOracle(ETHERFI_ORACLE);
        require(oracle.pauseUntilDuration() == ORACLE_PAUSE_UNTIL_DURATION, "oracle pauseUntilDuration");
        require(oracle.consensusVersion() == exp.consensusVersion, "oracle consensusVersion");
        require(!oracle.paused(), "oracle still paused");
        require(EtherFiAdmin(ETHERFI_ADMIN).maxValidatorFundingAmountPerDay() == VALIDATOR_FUNDING_CAP_PER_DAY, "funding cap");

        Liquifier liquifier = Liquifier(payable(LIQUIFIER));
        require(liquifier.quoteStEthWithCurve() == QUOTE_STETH_WITH_CURVE, "Curve quote flag");
        address[] memory par = stEthParDepositors();
        for (uint256 i = 0; i < par.length; i++) require(liquifier.stEthParDepositors(par[i]), "par depositor");
        CustomStEthFee[] memory fees = customStEthFees();
        EtherFiRedemptionManager rm = EtherFiRedemptionManager(payable(ETHERFI_REDEMPTION_MANAGER));
        for (uint256 i = 0; i < fees.length; i++) {
            require(rm.hasCustomStEthFee(fees[i].account), "custom fee flag");
            require(rm.customStEthFeeInBps(fees[i].account) == fees[i].feeInBps, "custom fee value");
        }

        (, bytes32[] memory roots) = StuckWithdrawals.all();
        for (uint256 i = 0; i < roots.length; i++) {
            require(!DM_PENDING.pendingWithdrawals(roots[i]), "stuck withdrawal still pending");
        }
        console2.log("[OK] end state verified");
    }

    // =====================================================================================
    // ================================ OUTPUT =============================================
    // =====================================================================================

    function _writePlan(Plan memory plan) internal {
        _writeTimelock(plan.upgrade, "upgrade_schedule.json", "upgrade_execute.json");
        _writeTimelock(plan.liquifierRecovery, "liquifier_recovery_schedule.json", "liquifier_recovery_execute.json");
        _writeTimelock(plan.operating, "ops_schedule.json", "ops_execute.json");
        _writeSafe(plan.preUpgradeMultisig, "pre_upgrade_multisig.json");
        _writeSafe(plan.postUpgradeMultisig, "post_upgrade_multisig.json");
        _writeSafe(plan.liquidRefer, "liquid_refer_upgrade.json");
        _writeSafe(plan.oracleUnpause, "oracle_unpause.json");
    }

    function _writeTimelock(Batch memory b, string memory scheduleFile, string memory executeFile) internal {
        if (b.targets.length == 0) return;
        bytes memory schedule = abi.encodeCall(
            TimelockController.scheduleBatch, (b.targets, b.values, b.data, bytes32(0), b.salt, b.delay)
        );
        bytes memory execute = abi.encodeCall(TimelockController.executeBatch, (b.targets, b.values, b.data, bytes32(0), b.salt));
        writeSafeJson(OUT_DIR, scheduleFile, b.safe, b.timelock, 0, schedule, 1);
        writeSafeJson(OUT_DIR, executeFile, b.safe, b.timelock, 0, execute, 1);
        _logBatch(b);
    }

    function _writeSafe(Batch memory b, string memory file) internal {
        writeSafeJson(OUT_DIR, file, b.safe, b.targets, b.values, b.data, 1);
        _logBatch(b);
    }

    function _logBatch(Batch memory b) internal pure {
        console2.log(string.concat("--- ", b.label, " ---"));
        console2.log("  signer Safe:", b.safe);
        if (b.timelock != address(0)) {
            console2.log("  timelock:   ", b.timelock);
            console2.log("  delay (s):  ", b.delay);
            console2.log("  salt:       ", vm.toString(b.salt));
        }
        for (uint256 i = 0; i < b.targets.length; i++) {
            console2.log("  call to", b.targets[i]);
            console2.logBytes(b.data[i]);
        }
    }

    // =====================================================================================
    // ================================ HELPERS ============================================
    // =====================================================================================

    function _newBatch(string memory label, address safe, address timelock, uint256 delay, bytes32 salt, uint256 cap)
        internal
        pure
        returns (Batch memory b)
    {
        b.label = label;
        b.safe = safe;
        b.timelock = timelock;
        b.delay = delay;
        b.salt = salt;
        b.targets = new address[](cap);
        b.values = new uint256[](cap);
        b.data = new bytes[](cap);
    }

    function _push(Batch memory b, uint256 n, address target, bytes memory data) internal pure returns (uint256) {
        b.targets[n] = target;
        b.data[n] = data;
        return n + 1;
    }

    /// Trims the preallocated arrays to the `n` calls actually pushed.
    function _shrink(Batch memory b, uint256 n) internal pure {
        address[] memory t = b.targets;
        uint256[] memory v = b.values;
        bytes[] memory d = b.data;
        assembly {
            mstore(t, n)
            mstore(v, n)
            mstore(d, n)
        }
    }
}
