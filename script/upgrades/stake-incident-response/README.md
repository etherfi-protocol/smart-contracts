# Stake incident-response upgrade

Deploy and governance scripts for PR #503 (with stacked PRs #507, #508, #512 to #521) and PR #509 (validator funding). One upgrade-timelock batch replaces 19 protocol implementations, recovers the 32 EigenLayer withdrawals stuck under the Liquifier, and moves `SUPER_GUARDIAN_ROLE` to the on-call Safe. The LiquidRefer owner Safe upgrades LiquidRefer separately.

## Files

| File | Purpose |
|---|---|
| `Params.s.sol` | Addresses, the PARAMETERS section (every tunable value), and the initcode recipe for each implementation |
| `Deploy.s.sol` | Deploys all 21 implementations through the CREATE2 factory and writes `deployments.json` |
| `Transactions.s.sol` | Checks the deployments, builds every batch, rehearses them on a fork, checks the end state, writes the Safe JSON files |
| `test/fork-tests/StakeIncidentResponseUpgrade.t.sol` | Runs the same code end to end on a mainnet fork |

## Prerequisites

- `forge build` at the release commit. Set `RELEASE_COMMIT` in `Params.s.sol` to it.
- Every value in the PARAMETERS section of `Params.s.sol` reviewed (table below). `ON_CALL_SAFE` must be set; the transaction script refuses to run without it.
- `MAINNET_RPC_URL` for a mainnet RPC.
- Pending EtherFiAdmin validator approval tasks enumerated (step 5).
- etherfi-oracle-node #396 ready to deploy. It reads the new report layout from #509 and replaces the current nodes after the upgrade.

## What gets upgraded

Every live implementation gates `upgradeTo` with `onlyUpgradeTimelock`, except LiquidRefer, whose live implementation only accepts its owner.

| Proxy | Why | Upgraded by |
|---|---|---|
| Blacklister | `isBlacklisted`; blacklist management to super guardian | Upgrade timelock |
| EETH, WeETH | `seizeBlacklistedFunds`; pause changes | Upgrade timelock |
| LiquidityPool | MembershipManager paths removed; `requestWithdrawBatch`; #509 funding | Upgrade timelock |
| Liquifier | Recovery via `LiquifierStuckWithdrawalRecovery`, then final impl; Curve quoting with par depositors | Upgrade timelock |
| EtherFiRestaker | `delegateTo` to operating timelock | Upgrade timelock |
| CumulativeMerkleRewardsDistributor, WithdrawRequestNFT, PriorityWithdrawalQueue, AuctionManager, EtherFiNodesManager, NodeOperatorManager | Pause changes only (inherited) | Upgrade timelock |
| EtherFiRedemptionManager | Custom stETH exit fee; directional limits | Upgrade timelock |
| WeETHWithdrawAdapter | `requestWithdrawBatch` | Upgrade timelock |
| EtherFiOracle | `PausableUntil`; #509 report hash | Upgrade timelock |
| EtherFiRateLimiter | Directional limits (#507) | Upgrade timelock |
| MembershipManager | Wind-down (#503, #517, #520) | Upgrade timelock |
| StakingManager, EtherFiAdmin | #509 per-validator funding | Upgrade timelock |
| LiquidRefer | Upgrades move to the upgrade timelock (#514) | LiquidRefer owner Safe |

Not upgraded, because their compiled bytecode is identical to master: RoleRegistry (comment change only), MembershipNFT, RevokeAdmin, DepositAdapter, RestakingRewardsRouter, EtherFiRewardsRouter, EtherFiNode.

## Order of operations

1. **Deploy.** Run:
   ```bash
   forge script script/upgrades/stake-incident-response/Deploy.s.sol:DeployStakeIncidentResponse \
       --rpc-url $MAINNET_RPC_URL --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY
   ```
   It writes `deployments.json`. Commit that file. EtherFiRedemptionManager, EtherFiRateLimiter and StakingManager link external libraries (`BucketLimiter`, `depositDataRootGenerator`); forge links them while running the script, so step 2 must run with the same forge version and build to reproduce the same CREATE2 addresses.
2. **Verify bytecode and build the batches.** Run:
   ```bash
   ON_CALL_SAFE=0x... forge script \
       script/upgrades/stake-incident-response/Transactions.s.sol:StakeIncidentResponseTransactions \
       --fork-url $MAINNET_RPC_URL -vvv
   ```
   It requires each address in `deployments.json` to be the CREATE2 address of this build with the live constructor arguments, rehearses every batch on the fork, checks the end state, then writes the JSON files. Before the deploy, add `DEPLOY_ON_FORK=true` for a dry run.
3. **Schedule both timelocks.** `ETHERFI_UPGRADE_ADMIN` signs `upgrade_schedule.json` (10 days). `ETHERFI_OPERATING_ADMIN` signs `ops_schedule.json` (2 days). With `SEPARATE_LIQUIFIER_RECOVERY_BATCH`, also `liquifier_recovery_schedule.json`.
4. **Wait** for the upgrade timelock delay.
5. **Shut down the oracle nodes.** Right before executing: make sure the last report that reached consensus has been executed (or that none is pending), execute or invalidate every open validator approval task, then stop every committee node. A report or task left in flight across the upgrade can never execute or be cleared, because #509 changes the report and task hashes. If tasks need invalidating, `ETHERFI_OPERATING_ADMIN` signs `pre_upgrade_multisig.json` (written only when `pendingApprovalTasksToInvalidate()` is non-empty). The oracle contract is not paused.
6. **Execute the upgrade.** `ETHERFI_UPGRADE_ADMIN` signs `upgrade_execute.json` (and `liquifier_recovery_execute.json` if separate). Rerun the fork test first: if any of the 32 stuck withdrawals fails (for example a frozen cbETH staker), the batch reverts.
7. **Execute the operating batch.** `ETHERFI_OPERATING_ADMIN` signs `ops_execute.json`. It must run after step 6: the live oracle has no `setPauseUntilDuration`.
8. **Post-upgrade multisig.** `ETHERFI_OPERATING_ADMIN` signs `post_upgrade_multisig.json`: Curve quoting on, validator funding cap, custom stETH fees at or above the default.
9. **LiquidRefer.** The LiquidRefer owner Safe signs `liquid_refer_upgrade.json`. It can run any time after the deploy.
10. **Start the oracle nodes on etherfi-oracle-node #396** on every committee node.
11. **Post-upgrade checks.** Read each proxy's ERC1967 slot against `deployments.json`, `roleHolders(SUPER_GUARDIAN_ROLE)`, `EtherFiOracle.pauseUntilDuration()` and `consensusVersion()`, `EtherFiAdmin.maxValidatorFundingAmountPerDay()`, `Liquifier.quoteStEthWithCurve()`, and that the 32 withdrawal roots are no longer pending. The first new-format oracle report should execute.

The upgrade is done when step 11 passes and the oracle has executed one report on the new layout.

Not in these scripts: the MembershipManager wind-down (holders exit themselves; `clawback` and `sweepRemainingFunds` follow later) and later par depositors or custom fees, which go through their own operating-timelock or multisig transactions.

## Parameters

All live in the PARAMETERS section of `Params.s.sol`. Live values read on 2026-12-23, block 26692520.

| Parameter | Assumed value | Live today | Applied by |
|---|---|---|---|
| `RELEASE_COMMIT` | `341e74c8` (head of #509) | n/a | Salts only |
| `ON_CALL_SAFE` | `address(0)`, must be set | n/a | Upgrade timelock (`grantRole`) |
| `REVOKE_EXEC_GUARDIAN_SUPER_GUARDIAN` | `true` | exec guardian (1 of 6) holds it | Upgrade timelock (`revokeRole`) |
| `REVOKE_OPERATING_MULTISIG_SUPER_GUARDIAN` | `false` | operating multisig holds it | Upgrade timelock (`revokeRole`) |
| `SEPARATE_LIQUIFIER_RECOVERY_BATCH` | `false` | n/a | Upgrade timelock |
| `ORACLE_PAUSE_UNTIL_DURATION` | 1 day | 0 (no timed pause yet) | Operating timelock |
| `PAUSE_UNTIL_*` (12 proxies) | equal to live, so skipped | 8 h (eETH, weETH), 1 day (LP, Liquifier, WRN, RM, PWQ, adapter), 2 days (Restaker, CMRD, AuctionManager, NodesManager) | Operating timelock |
| consensus version | live + 1, read when built | 1 | Operating timelock |
| `VALIDATOR_FUNDING_CAP_PER_DAY` | 20,000 ETH | not present (0 after upgrade) | Operating multisig |
| `QUOTE_STETH_WITH_CURVE` | `true` | `false` | Operating multisig |
| `stEthParDepositors()` | empty | n/a | Operating timelock |
| `customStEthFees()` | empty | n/a | Operating timelock below the default fee (30 bps), multisig otherwise |
| `pendingApprovalTasksToInvalidate()` | empty | to enumerate | Operating multisig, before the upgrade |

## Role holders

`RoleRegistry.owner()` is the upgrade timelock, so only that batch can grant or revoke roles. `SUPER_GUARDIAN_ROLE` today: the operating multisig (4 of 7) and the exec guardian Safe (1 of 6). After the batch with defaults: the operating multisig and the on-call Safe. The exec guardian keeps `GUARDIAN_ROLE` (timed pauses). The full holder list is recorded in `Params.s.sol`.
