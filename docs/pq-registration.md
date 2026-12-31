# Registering and consolidating validators through EtherFiNode

The [node](../src/staking/EtherFiNode.sol) calls the [EIP-8483](https://eips.ethereum.org/EIPS/eip-8483)
queue for validators that withdraw to the node itself. EigenPod credentials require the pod to
submit the request. The two direct queue methods reject pod-backed sources, including retired pods.
The existing EIP-7251 route remains separate.

## Audit and deployment

Start review against the pinned fixture. The queue and verifier addresses and code hashes
are compile-time constants. No role can change them on a live implementation. Before scheduling
the upgrade, compare both deployed runtimes against the approved hashes and verify the queue
references that verifier. If either differs, refresh the fixture and constants, review the diff,
repeat the rehearsal and use the new implementation in the proposal.

## Before scheduling

1. Contracts verifies the final queue and verifier addresses, runtime hashes and the verifier
   called by the queue. The constants match the [draft execution fixture](../test/common/eip8483.json).
   A mismatch requires a new build and review. Confirm the withdrawal format against the
   [Izar draft](https://github.com/ethereum/consensus-specs/blob/c837e9f46f9911ef181c2b133d87e25b91b1b2f7/specs/izar/beacon-chain.md#L4086-L4149).
2. Governance checks live timelock delays, roles, limiter capacity and implementation addresses.
   Simulate both upgrades from the authorized senders on a current fork. Preserve constructor
   dependencies. Upgrade the manager proxy and the node beacon via StakingManager. Verify
   implementation hashes and sample withdrawal addresses for nodes with and without pods.
3. The operating timelock grants the housekeeping relayer each required selector on its specific
   source node through `updateAllowedForwardedExternalCalls`. For PQ consolidations alone, also
   allow that node to consume `CONSOLIDATION_REQUEST_LIMIT_ID`. Each move reserves 8,192 ETH
   in gwei. Review the shared bucket alongside ordinary requests. Never grant raw queue access.
   Keep the relayer separate from Safe signers.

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

1. Ops verifies the final 40-byte XMSS public key against the validator index and withdrawal
   address. The Safe links `bytes8(0) || XMSS` to the original bid ID through
   `linkLegacyValidatorIds`. Check the ID resolves to the expected node first. An incorrect
   link cannot be overwritten. Stop on a missing or conflicting mapping. Batch once per
   surviving validator key, including pod-backed survivors. Skip keys already mapped to the
   correct node. Duplicate keys revert the entire batch. Reuse the mapping for later partial
   withdrawals and full exits. Consolidated sources need no new key link. Housekeeping may
   prepare and reconcile the batch. Only the operating Safe authorizes the links.
2. The executor calls `requestExecutionLayerTriggeredWithdrawal` with that 48-byte key and
   the exact fee. A positive amount consumes the requested gwei. Zero requests a full exit
   and reserves 8,192 ETH for XMSS or 2,048 ETH for BLS. Check available capacity first.
   The manager retains historical links and cannot detect a stale key or fork phase.
3. `requestConsolidation` accepts the same key format. Each move reserves 8,192 ETH for an XMSS
   source or 2,048 ETH for BLS from `CONSOLIDATION_REQUEST_LIMIT_ID`.
4. Verify consensus acceptance and reconcile the payout separately. Test the live EigenPod
   implementation before using that route. Automatic excess sweeps need no request.

## Rehearsal

Run `forge test --match-path 'test/EtherFiNodePQ*.t.sol'` and, with an archive RPC,
`forge test --match-contract EtherFiNodePQForkTest`. The fork uses synthetic validator links
and fixture code. Rehearse consensus intake, replacements, migration and payouts on a devnet.
