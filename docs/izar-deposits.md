# Creating validators through the Izar deposit contract

From Izar, Ethereum refunds deposits sent to the old contract. New validators go through the
[EIP-8394](https://eips.ethereum.org/EIPS/eip-8394) contract, which takes an XMSS key, a VRF root,
a withdrawal address, a maximum balance and a proof that covers all four. Its address is not final
and it rejects deposits before Izar.

## How a deposit works

1. A validator spawner calls `LiquidityPool.batchRegisterPQ` with the keys, proofs, amounts and bids.
2. Oracle operations calls `LiquidityPool.batchCreatePQValidators` with the same data.
   `StakingManager` sends the full amount, from 32 to 8,192 ETH per validator, in one call.

The old flow sent 1 ETH first because the old contract accepts any withdrawal address for a key.
Here the proof covers the withdrawal address and the contract rejects a key already in use. If
someone deposits our key first, our call reverts and the ETH stays in the pool. A copy of our own
proof can only create the validator we intended, funded by the sender. Top it up from there.

`StakingManager` derives the withdrawal address from the node and sets the maximum balance to
8,192 ETH. It rejects nodes with an EigenPod, including retired pods. It links eight zero bytes
followed by the XMSS key to the node, so withdrawals and consolidations need no further link.

## Before Izar

1. Compare the deployed contract with the released EIP: calldata tags, record layout, verifier and
   System Registry. The tests use the [reference contract](../test/common/CredentialDepositContract.sol)
   with a stub verifier. Repeat them with the release bytecode and a real operator proof.
2. Upgrade `StakingManager` before `LiquidityPool`. The manager and the node need no change beyond
   [the registration release](pq-registration.md).
3. The operating timelock creates `PQ_DEPOSIT_LIMIT_ID` with `StakingManager` as its consumer. Its
   capacity is the most new stake allowed through this route, in gwei. Without it deposits revert.
4. The operating timelock calls `setPQDepositContract`. It can be set only once.
5. Stop the 1 ETH deposits, second deposits and top-ups on the old contract early enough for the
   deposit queue to clear. The contracts do not detect the fork.

## After Izar

1. Check each operator's proof offchain against the key, VRF root, node address and 8,192 ETH.
2. Fund one 32 ETH validator. Confirm the consensus record and its activation before the rest.
3. An accepted transaction does not prove that consensus accepted the validator.

This release does not cover top-ups through the new contract or the oracle's funding tasks.

## Tests

Run `forge test --match-path test/PQValidatorDeposit.t.sol` and, with an archive RPC,
`forge test --match-contract PQValidatorDepositForkTest`.
