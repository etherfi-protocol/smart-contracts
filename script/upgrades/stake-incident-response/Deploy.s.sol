// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Script.sol";

import {StakeIncidentResponseParams} from "./Params.s.sol";

/**
 * Stake incident-response upgrade: deploy every new implementation.
 *
 * Deploys 21 implementations through the shared CREATE2 factory with DEPLOY_SALT (from
 * RELEASE_COMMIT): the 19 upgraded protocol contracts, the one-shot
 * LiquifierStuckWithdrawalRecovery (#508) and the new LiquidRefer (#514). Every constructor
 * argument is read from the live proxy's immutables (see Params.s.sol, initCode), so the new
 * implementations keep the deployed wiring. Reruns are idempotent: an address that already holds
 * the expected code is reused.
 *
 * Writes the addresses to deployments.json, which Transactions.s.sol reads.
 *
 * Usage:
 *   forge script script/upgrades/stake-incident-response/Deploy.s.sol:DeployStakeIncidentResponse \
 *       --rpc-url $MAINNET_RPC_URL --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY
 */
contract DeployStakeIncidentResponse is StakeIncidentResponseParams {
    function run() public {
        console2.log("=== Stake incident-response upgrade: deploy ===");
        console2.log("RELEASE_COMMIT:", vm.toString(RELEASE_COMMIT));
        console2.log("DEPLOY_SALT:   ", vm.toString(DEPLOY_SALT));

        vm.startBroadcast();
        address[21] memory impls = deployAll();
        vm.stopBroadcast();

        writeDeployments(impls);
    }

    /// Deploys (or reuses) every implementation. Public so the fork test runs the same code path.
    function deployAll() public returns (address[21] memory impls) {
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            Impl id = Impl(i);
            bytes memory code = initCode(id);
            impls[i] = deploy(implName(id), "", code, DEPLOY_SALT, false, FACTORY);
            require(impls[i].code.length > 0, string.concat("no code at ", implName(id)));
            console2.log(string.concat(implName(id), " impl:"), impls[i]);
        }
    }

    function writeDeployments(address[21] memory impls) public {
        string memory key = "deployments";
        string memory json;
        for (uint256 i = 0; i < IMPL_COUNT; i++) {
            json = vm.serializeAddress(key, implName(Impl(i)), impls[i]);
        }
        vm.writeJson(json, string.concat(vm.projectRoot(), "/", DEPLOYMENTS_FILE));
        console2.log("Wrote", DEPLOYMENTS_FILE);
    }
}
