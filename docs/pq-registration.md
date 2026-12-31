# Registering and consolidating validators through EtherFiNode

The [node](../src/staking/EtherFiNode.sol) calls the [EIP-8483](https://eips.ethereum.org/EIPS/eip-8483)
queue for validators that withdraw to the node itself. EigenPod credentials require the pod to
submit the request. The two direct queue methods reject pod-backed sources, including retired pods.
The existing EIP-7251 route remains separate.

## Setting the queue address

`StakingManager.pqQueue` starts at zero and nodes read it through the manager. Until it is set,
submissions revert with `TargetIsNotContract`, so the upgrade can ship before Ethereum deploys the
queue. The operating timelock sets it with `setPQQueue`. The address must have code and can be set
only once, so a wrong value needs a `StakingManager` upgrade. The operating Safe cannot set it: the
Safe already approves payloads, and choosing the target too would let it make a node call any
contract without the timelock.

EIP-8483 changed the address during December 2026. Wait for the final deployment, then compare the
queue and verifier runtimes with the released EIP and confirm the queue calls that verifier. The
contracts check only that code exists. The timelock delay is the time to repeat that comparison.

## Before scheduling

1. Contracts compares the [draft execution fixture](../test/common/eip8483.json) with the released
   queue and verifier. A mismatch requires a new fixture and test run. Confirm the withdrawal
   format against the
   [Izar draft](https://github.com/ethereum/consensus-specs/blob/c837e9f46f9911ef181c2b133d87e25b91b1b2f7/specs/izar/beacon-chain.md#L4086-L4149).
2. Governance checks live timelock delays, roles, limiter capacity and implementation addresses.
   Simulate the upgrades from the authorized senders on a current fork. Build the node with
   the same role registry and rate limiter as the manager, and preserve the other constructor
   dependencies. Upgrade `StakingManager` first, because nodes read `pqQueue` from it on every
   forwarded call. Then upgrade the manager proxy and the node beacon. Verify
   implementation hashes and sample withdrawal addresses for nodes with and without pods.
3. [The upgrade script](../script/upgrades/pq-registration/transactions.s.sol) builds three timelock
   batches from live state, rehearses them on a fork and prints the Safe calldata:
   - The operating timelock creates `FULL_EXIT_REQUEST_LIMIT_ID` with the manager as its consumer.
     Execute this before the upgrade. Without it, every full exit reverts.
   - The upgrade timelock upgrades the three contracts.
   - The operating timelock lets the housekeeping relayer call `registerPQ` on each node in
     [nodes.json](../script/upgrades/pq-registration/nodes.json). Execute this after the upgrade.
     Add the continuing nodes to that file first. For nodes added later, run `allowNodes()`.
4. `EXIT_REQUEST_LIMIT_ID` now covers partial withdrawals only. The new manager reserves 8,192 ETH,
   the Izar maximum, for every full exit and consolidation. The previous one reserved 2,048 ETH.
   BLS validators are overcharged until Izar, which keeps one charge for both key types. The script
   sets 245,760 ETH of full-exit capacity, refilled over a day. That is 30 full exits a day, the
   same number as before.
5. The script does not change `CONSOLIDATION_REQUEST_LIMIT_ID`. At its present capacity the new
   manager allows a quarter of the previous number of moves. Keeping that number needs four times
   the capacity and refill rate. Update offchain tools that assume 2,048 ETH per exit or read only
   the old exit limit.
6. `requestPQConsolidation` needs its own grants, which the script leaves out. The operating
   timelock allows the relayer that selector on each source node and lets that node consume
   `CONSOLIDATION_REQUEST_LIMIT_ID`. Never grant raw queue access. Keep the relayer separate from
   Safe signers.

## Before Izar

- Ops checks the BLS index, withdrawal address, operator and manager mapping in finalized state.
  For `registerPQ`, verify all 2,394 bytes, including the VRF root and sweep threshold in whole ETH.
  The proof does not bind those two fields. The node rejects an empty VRF root but cannot detect a
  wrong one, and Izar has no request to change it later. Before the Safe approves, ask the operator
  for a VRF proof for a slot that has already passed and check it against the root with the
  [Izar draft](https://github.com/ethereum/consensus-specs/blob/master/specs/izar/beacon-chain.md#new-is_valid_vrf_proof)'s
  `is_valid_vrf_proof`. Never ask for the VRF seed.
- For `requestPQConsolidation`, encode source BLS key, 32 zero bytes and destination BLS key.
  Confirm a finalized self-registration on the active, non-exiting podless destination. Check
  capacity after earlier moves. Exclude exiting sources and never schedule both consolidation
  routes for a source. The contract checks linkage and credentials, not consensus eligibility.
- Never move a validator that other validators point at. Its move replaces its registration, so
  Izar skips their moves and forces them to exit. Before the Safe approves a move, check finalized
  consensus records, queued requests and unsubmitted approvals, including pod-backed sources, and
  stop if any names the source as its target. As a backstop, once a node submits `registerPQ` for
  a validator, both of its consolidation routes reject that validator as a source with
  `PQSourceRegistered`. `revokePQ` does not clear this. The validator can still replace its key,
  receive stake or exit. A full exit before Izar strands its sources too and is not blocked.
- The operating Safe calls `approvePQ` with the source pubkey hash, exact payload hash and
  expiry. Verify stored approval. The relayer simulates and submits
  `manager.forwardExternalCall([node], [encodedNodeCall], node)` with zero ETH. Expect the
  payload hash back. An older fallback can return success with empty data.
- `registerPQ` also links the submitted XMSS key to the node, in the same transaction, through
  `StakingManager.linkXMSSKey`. Izar identifies validators only by that key, so this link is what
  lets the manager find the node for later withdrawals. It reads no legacy validator ID. The call
  reverts if the key is linked to another node. Submitting the same key again keeps its link.
- Verify the node event and queue record, then reconcile the latest finalized consensus record
  before the cutoff. Both request types share one approval. `revokePQ` permits replacement
  but cannot cancel a queued request. Remove selector and limiter grants after reconciliation.

## EigenPod credentials

Use the existing manager forwarders when EigenLayer publishes its methods. The pod must make
the final call to the queue. Retiring a pod does not change the withdrawal address.

1. Contracts verifies the deployed pod implementation, exact ABI, owner permissions, proof
   submitter rights and support for active and retired pods. Both forwarders send zero ETH.
   Stop if the method needs value or the pod cannot submit as the withdrawal address.
2. Ops checks each node against `deployedEtherFiNodes`, the pod owner and beacon credentials.
   The Safe can call `backfillExistingEtherFiNodes` for verified missing nodes. Confirm the
   Safe still holds a forwarding role. At block 26,746,908 it passed this check on a fork.
3. The operating timelock grants the Safe the reviewed selector via
   `updateAllowedForwardedEigenpodCalls`. Use `forwardEigenPodCall(nodes, data)` to batch
   calls to each node's own pod. For a grant restricted to one pod address, use
   `updateAllowedForwardedExternalCalls` and `forwardExternalCall(nodes, data, pod)`.
   Grant just the route required. Never target the registration queue through a pod owner.
4. The Safe signs the exact decoded pod calls. Neither route enforces the direct path's payload
   approval, target restrictions or rate limit. Check each source, destination, operator,
   finalized target registration, available room and aggregate exposure before signing.
   Keep these selectors off automation keys. Simulate from the Safe on a live fork, then
   reconcile a canary with the pod as queue caller. Revoke both kinds of grants after use.
5. The fork rehearsal exercises a real read-only pod method. Run it again with the released
   registration and consolidation methods before submitting any migration requests.

## After Izar

1. Keys submitted through `registerPQ` are already linked. Ops compares each validator's finalized
   XMSS key and withdrawal address with its link before using the key. They can differ in two cases.
   Consensus ignores a registration if the validator is exiting, its withdrawal address is not the
   node, or another validator already registered the key. A later registration replaces an earlier
   one, and the replaced key stays linked to the node. Never withdraw from or consolidate into a
   linked key that is not the validator's finalized key.

   Fallback: the Safe can link `bytes8(0) || XMSS` to the original bid ID through
   `linkLegacyValidatorIds`. A validator that registered through an EigenPod needs it, because it
   never calls `registerPQ`. Check that the ID resolves to the expected node first. A link cannot
   be overwritten, and one duplicate key reverts the whole batch.
2. The executor calls `requestExecutionLayerTriggeredWithdrawal` with that 48-byte key and
   the exact fee. A positive amount consumes the requested gwei from
   `EXIT_REQUEST_LIMIT_ID`. Zero requests a full exit and reserves 8,192 ETH from
   `FULL_EXIT_REQUEST_LIMIT_ID` for either key type. Check available capacity first.
   The manager retains historical links and cannot detect a stale key or fork phase.
3. `requestConsolidation` accepts the same key format. Each move reserves 8,192 ETH from
   `CONSOLIDATION_REQUEST_LIMIT_ID` for either key type.
4. Verify consensus acceptance and reconcile the payout separately. Test the live EigenPod
   implementation before using that route. Automatic excess sweeps need no request.

## Rehearsal

Run `forge test --match-path 'test/EtherFiNodePQ*.t.sol'` and, with an archive RPC,
`forge test --match-contract EtherFiNodePQForkTest`. The fork uses synthetic validator links
and fixture code. Rehearse consensus intake, replacements, migration and payouts on a devnet.
