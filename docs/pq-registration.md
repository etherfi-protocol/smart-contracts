# Registering validator keys through EtherFiNode

[EtherFiNodePQ](../src/staking/EtherFiNodePQ.sol) is an EtherFiNode beacon implementation that
submits [EIP-8483](https://eips.ethereum.org/EIPS/eip-8483) registrations. An EIP-8483
registration gives a validator a post-quantum XMSS signing key. The operating Safe approves the
exact request on the node, and a housekeeping key relays it. EtherFiNodesManager is unchanged.

The relay call is `manager.forwardExternalCall([node], [registerPQ calldata], node)`. The manager
checks the relayer's role and permission, and the node then calls itself. `registerPQ` rejects
every other caller. It works only for nodes without an EigenPod, because the queue records the node
as the source and that must match the validator's withdrawal address.

An older node accepts these calls through its empty fallback and does nothing. A successful
transaction is therefore not proof of an approval or a submission. Check the node's events.

## Prerequisites

- The final queue and leanXMSS verifier addresses, and reviewed hashes of their runtime code.
- Confirmation that the reviewed queue calls the reviewed verifier.
- A housekeeping key for the relayer that is separate from every operating Safe signer.

## Roll out

1. Contracts deploys `EtherFiNodePQ` with the live node's four constructor addresses and the
   reviewed queue and verifier values. These values are immutable, so changing one needs another
   beacon upgrade.
2. Contracts compares the deployed bytecode with the reviewed build and simulates the upgrade on a
   current fork.
3. The upgrade timelock calls `StakingManager.upgradeEtherFiNode`. This upgrades all proxies on
   that beacon. Check the existing pod and withdrawal addresses through representative proxies.
4. Contracts confirms that the beacon returns the new implementation, and that `pqQueue()` and
   `pqVerifier()` return the reviewed addresses through a node proxy.
5. After step 4 passes, the operating timelock calls `updateAllowedForwardedExternalCalls` once per
   node, with the relayer, `EtherFiNodePQ.registerPQ.selector`, the node as target, and `true`.
   Never grant a permission that targets the queue. The node rejects those forwards as well.
6. Ops registers one validator as a canary. Verify the queue record before widening submission.
   During pre-registration, consensus cannot yet accept a queued record. Rehearse the full
   transition on a devnet and require finalized registration before routing stake to the target.

At block 26,745,801 the upgrade delay was ten days and the operating delay was two days.
Governance can schedule the permission change during the upgrade delay. Execute the grant
only after verifying the new implementation. No new role grant or BLS prefix grant is needed.

Any later beacon upgrade must keep this code. Returning to plain `EtherFiNode` removes the block on
queue forwards and makes relays succeed without doing anything.

## Register a validator

1. Ops checks the validator index, BLS public key and withdrawal address against finalized beacon
   state and the manager's mapping.
2. The Safe signers verify all 2,394 bytes against the operator's authenticated manifest,
   including BLS and XMSS keys, VRF root, sweep threshold and proof. The threshold is in whole
   ETH, from 32 through 8,192. The proof does not cover the VRF
   root or the threshold, so confirm both separately.
3. The Safe calls `approvePQ` on the node with the manager's `calculateValidatorPubkeyHash` result,
   the Keccak-256 hash of the request, and a Unix deadline before the
   [EIP-8588 cutoff](https://eips.ethereum.org/EIPS/eip-8588).
4. Ops confirms that the node emitted `PQRegistrationApproved` and that `pqApproval` returns the
   expected hash.
5. The relayer simulates the forward, checks that it returns the 32-byte request hash, and sends it.
6. The relayer confirms that the receipt contains `PQRegistrationSubmitted`, emitted by the node
   address, with the expected public key hash and request hash.
7. Match the queue's log against the node address and approved fields. Ops tracks queue
   inclusion, consensus acceptance and finality separately. On a timeout, reconcile logs and
   approval state before retrying. Do not let the sender approve its own replacement.

A registration is done when finalized beacon state shows the approved XMSS key, VRF root and
threshold for that validator index.

## Stop and recover

- To stop one registration, the Safe calls `revokePQ` on the node. This works while the manager is
  paused, but it cannot cancel a request that has reached the queue.
- To stop the relayer, use the registry's `revokeFast` on its housekeeping role. This also stops the
  key's other housekeeping jobs. The operating timelock can remove only the node permission, after
  its delay.
- Pausing the manager stops all registrations, but it also stops exits and other node operations.
- A reverted submission keeps its approval. A successful one marks the approval as submitted, and
  the Safe must revoke it before approving a replacement.

After the last registration is final, remove every relay permission and reconcile each validator.

Run `forge test --use 0.8.27 --match-path 'test/EtherFiNodePQ*.t.sol'` for local coverage.
With an archive-capable `MAINNET_RPC_URL`, run
`forge test --use 0.8.27 --match-contract EtherFiNodePQForkTest`. The fork tests use a
synthetic validator link and Ethereum's draft fixture. They do not exercise consensus intake.
