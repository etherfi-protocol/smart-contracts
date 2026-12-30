// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EtherFiNodePQInteropTest} from "@tests/EtherFiNodePQInterop.t.sol";
import {EtherFiNode} from "@etherfi/staking/EtherFiNode.sol";
import {EtherFiNodePQ} from "@etherfi/staking/EtherFiNodePQ.sol";
import {EtherFiNodesManager} from "@etherfi/staking/EtherFiNodesManager.sol";
import {StakingManager} from "@etherfi/staking/StakingManager.sol";

/// @dev Replays the public test vector through the deployed manager and two beacon proxies.
///      Only the fork receives the draft runtimes, synthetic validator link and relay permission.
contract EtherFiNodePQForkTest is EtherFiNodePQInteropTest {
    address internal constant UPGRADE = 0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761;
    address internal constant POD_NODE = 0x74B87A389f7fcC468A472370Dc151264D8b32796;

    function setUp() public override {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"), 26_745_801);
        manager = EtherFiNodesManager(0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F);
        node = EtherFiNodePQ(payable(0x393387063500AE94DA411af46feBF5c379B096D8));
        safe = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
        timelock = 0xcD425f44758a08BaAB3C4908f3e3dE5776e45d7a;
        relayer = 0x67E10B7764A99165665557B3E6cF24555bfC88c3;
        staking = address(manager.stakingManager());
        _loadFixture();
        _upgradeBeacon();

        bytes memory pubkey = _pubkey(payload);
        key = manager.calculateValidatorPubkeyHash(pubkey);
        vm.prank(staking);
        manager.linkPubkeyToNode(pubkey, address(node), type(uint64).max - 1);
        _allowRelay(relayer, true);
    }

    function _upgradeBeacon() private {
        StakingManager staker = StakingManager(payable(staking));
        address pool = address(node.liquidityPool());
        address pods = address(node.eigenPodManager());
        address delegation = address(node.delegationManager());
        address pod = address(EtherFiNode(payable(POD_NODE)).getEigenPod());
        assertNotEq(pod, address(0));
        assertEq(address(node.getEigenPod()), address(0));
        EtherFiNode original = new EtherFiNode(pool, address(manager), pods, delegation);
        assertEq(address(original).codehash, staker.implementation().codehash);

        EtherFiNodePQ next =
            new EtherFiNodePQ(pool, address(manager), pods, delegation, _config(QUEUE, VERIFIER));
        vm.prank(UPGRADE);
        staker.upgradeEtherFiNode(address(next));
        assertEq(staker.implementation(), address(next));
        assertEq(node.pqQueue(), QUEUE);
        assertEq(EtherFiNodePQ(payable(POD_NODE)).pqQueue(), QUEUE);
        assertEq(address(EtherFiNode(payable(POD_NODE)).getEigenPod()), pod);
        assertEq(address(node.getEigenPod()), address(0));
    }
}
