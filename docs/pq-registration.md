# Registering validator keys through EtherFiNode

[EtherFiPQRegistrar](../src/staking/EtherFiPQRegistrar.sol) accepts one approved
[EIP-8483](https://eips.ethereum.org/EIPS/eip-8483) registration per call. The registrar uses
the existing manager and node implementations. An operator supplies public data and keeps the
signing keys. The podless EtherFiNode calls the queue with zero ETH.

## Before granting access

1. Contracts checks the final validator queue and leanXMSS verifier addresses and runtime
   hashes against the reviewed release. Confirm that the queue calls that verifier. Supply both
   pairs and the deployed NodesManager proxy to the immutable constructor. An address or hash
   change requires a new registrar and fresh permissions. The contract checks live code on
   each submission, so reviewers can test it before Ethereum deploys the endpoints.
2. Governance checks the manager's registry, its owner and the deployed delay for each
   operation. At Ethereum block 26,745,643 the upgrade timelock owned the registry (240 hours).
   Grant the registrar `HOUSEKEEPING_OPERATIONS_ROLE` through that owner. This role carries
   other permissions. Review the deployed registrar bytecode and its sole forwarding path
   before granting it. Keep this role and raw forwarding permissions away from operators.
3. In parallel, the operating timelock (48 hours at the same snapshot) authorizes the registrar
   through `updateAllowedForwardedExternalCalls` for the validator queue and each distinct
   four-byte BLS prefix. The manager treats these bytes as a selector. A prefix can match
   several validators or a consolidation. The registrar checks the entire request.
4. Simulate each permission change and the first submission as the intended senders on a
   current fork. Verify the deployed queue, verifier, manager, node and role assignments.
   Review any other forwarding grants to this queue. A different authorized route could
   replace an existing registration outside the registrar.

## For each validator

1. Ops checks the operator assignment, beacon index, BLS public key and withdrawal address
   against both finalized beacon state and the manager mapping. Require a podless node.
2. The operating Safe reviews the raw 2,394 bytes, including the XMSS key, VRF root, threshold
   in whole ETH (32 through 8,192) and proof. Confirm the intended threshold separately. The
   proof alone does not bind the VRF root or threshold. Call `approve` with the manager's
   `calculateValidatorPubkeyHash` result, node, operator address, Keccak-256 of all request
   bytes and a Unix deadline before the [cutoff](https://eips.ethereum.org/EIPS/eip-8588).
3. The approved operator calls `register` with those bytes. A revert preserves the approval.
   After success, Ops tracks queue inclusion, consensus acceptance and finality separately.
   On a migration devnet, check the latest finalized XMSS key, VRF root, threshold and index
   before authorizing production use. A submitted request can miss the dequeue cutoff.

## Stop and recover

The operating Safe can pause, revoke an approval while paused, then unpause. Unexpired,
unrevoked approvals resume. A successful submission clears the operator and retains the
payload hash. Any replacement requires explicit revocation and fresh approval. Revocation
cannot cancel a queued request. Check finality and remaining time before any replacement.

After the last confirmed registration, pause the registrar, remove all prefix permissions
and revoke its role. The registry's revoke admin can use `revokeFast` to stop submissions.
Verify the final permissions and reconcile every index.

Run `forge test --use 0.8.27 --match-path 'test/EtherFiPQRegistrar*.t.sol'` for local coverage.
