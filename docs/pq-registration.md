# Registering and consolidating validators through EtherFiNode

The [node](../src/staking/EtherFiNode.sol) calls the [EIP-8483](https://eips.ethereum.org/EIPS/eip-8483)
queue for validators that withdraw to the node itself. EigenPod credentials require the pod to
submit the request. Both PQ entry points reject pod-backed sources, including retired pods.
The existing EIP-7251 route remains separate.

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
  The proof does not bind those two fields.
- For `requestPQConsolidation`, encode source BLS key, 32 zero bytes and destination BLS key.
  Confirm a finalized self-registration on the active, non-exiting podless destination. Check
  capacity after earlier moves. Exclude exiting sources and never schedule both consolidation
  routes for a source. The contract checks linkage and credentials, not consensus eligibility.
- The operating Safe calls `approvePQ` with the source pubkey hash, exact payload hash and
  expiry. Verify stored approval. The relayer simulates and submits
  `manager.forwardExternalCall([node], [encodedNodeCall], node)` with zero ETH. Expect the
  payload hash back. An older fallback can return success with empty data.
- Verify the node event and queue record, then reconcile the latest finalized consensus record
  before the cutoff. Both request types share one approval. `revokePQ` permits replacement
  but cannot cancel a queued request. Remove selector and limiter grants after reconciliation.

## After Izar

1. Ops verifies the final 40-byte XMSS public key against the validator index and withdrawal
   address. The Safe links `bytes8(0) || XMSS` to the original bid ID through
   `linkLegacyValidatorIds`. Check the ID resolves to the expected node first. An incorrect
   link cannot be overwritten. Stop on a missing or conflicting mapping.
2. The executor calls `requestExecutionLayerTriggeredWithdrawal` with that 48-byte key and
   the exact fee. A positive amount consumes the requested gwei. Zero requests a full exit
   and reserves 8,192 ETH for XMSS or 2,048 ETH for BLS. Check available capacity first.
   The manager retains historical links and cannot detect a stale key or fork phase.
3. Verify consensus acceptance and reconcile the payout separately. Test the live EigenPod
   implementation before using that route. Automatic excess sweeps need no request.

## Rehearsal

Run `forge test --match-path 'test/EtherFiNodePQ*.t.sol'` and, with an archive RPC,
`forge test --match-contract EtherFiNodePQForkTest`. The fork uses synthetic validator links
and fixture code. Rehearse consensus intake, replacements, migration and payouts on a devnet.
