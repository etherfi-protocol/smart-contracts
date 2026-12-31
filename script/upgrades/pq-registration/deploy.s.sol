// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import "forge-std/Script.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";
import {Deployed} from "@scripts/deploys/Deployed.s.sol";
import {Utils, ICreate2Factory} from "@scripts/utils/utils.sol";

/**
 * @title DeployPQRegistration
 * @notice Deploys the three implementations changed by the XMSS registration work (PR #525).
 *
 * StakingManager       UUPS proxy  -> upgradeTo
 * EtherFiNodesManager  UUPS proxy  -> upgradeTo
 * EtherFiNode          beacon impl -> StakingManager.upgradeEtherFiNode
 *
 * EtherFiNodesManager is 33 bytes under the EIP-170 limit, so compile with the repo's pinned
 * settings and check `forge build --sizes` before broadcasting.
 *
 * command:
 * forge script script/upgrades/pq-registration/deploy.s.sol:DeployPQRegistration \
 *   --fork-url $MAINNET_RPC_URL --verify --etherscan-api-key $ETHERSCAN_API_KEY
 */
contract DeployPQRegistration is Script, Deployed, Utils {
    ICreate2Factory public constant factory =
        ICreate2Factory(0x356d1B83970CeF2018F2c9337cDdb67dff5AEF99);

    /// @dev CREATE2 salt. A change to any implementation already changes its address.
    bytes32 public constant DEPLOY_SALT = keccak256("etherfi.pq-registration.pr525");

    address public stakingManagerImpl;
    address public etherFiNodesManagerImpl;
    address public etherFiNodeImpl;

    function run() public virtual {
        vm.startBroadcast();
        _deployAll();
        vm.stopBroadcast();

        console2.log("StakingManager impl:     ", stakingManagerImpl);
        console2.log("EtherFiNodesManager impl:", etherFiNodesManagerImpl);
        console2.log("EtherFiNode impl:        ", etherFiNodeImpl);
    }

    /// @notice CREATE2-deploys the implementations, reusing any that already exist, so the
    ///         transactions script can call it to stage a fork before the real broadcast.
    function _deployAll() internal {
        stakingManagerImpl = _deployImpl(
            "StakingManager",
            type(StakingManager).creationCode,
            abi.encode(
                LIQUIDITY_POOL,
                ETHERFI_NODES_MANAGER,
                ETH2_DEPOSIT_CONTRACT,
                AUCTION_MANAGER,
                ETHERFI_NODE_BEACON,
                ROLE_REGISTRY
            )
        );
        etherFiNodesManagerImpl = _deployImpl(
            "EtherFiNodesManager",
            type(EtherFiNodesManager).creationCode,
            abi.encode(STAKING_MANAGER, ROLE_REGISTRY, ETHERFI_RATE_LIMITER)
        );
        etherFiNodeImpl = _deployImpl(
            "EtherFiNode",
            type(EtherFiNode).creationCode,
            abi.encode(
                LIQUIDITY_POOL,
                ETHERFI_NODES_MANAGER,
                EIGENLAYER_POD_MANAGER,
                EIGENLAYER_DELEGATION_MANAGER,
                ROLE_REGISTRY,
                ETHERFI_RATE_LIMITER
            )
        );
    }

    function _deployImpl(string memory name, bytes memory code, bytes memory args)
        private
        returns (address)
    {
        return deploy(name, args, abi.encodePacked(code, args), DEPLOY_SALT, false, factory);
    }
}
