pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "@scripts/deploys/Deployed.s.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IDelayedWithdrawalRouter.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IEigenPodManager.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IBeaconChainOracle.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/IDelegationManager.sol";
import "@tests/eigenlayer-mocks/BeaconChainOracleMock.sol";
import "@etherfi/interfaces/eigenlayer-interfaces/ITimelock.sol";
import "@tests/mocks/MockEigenPodManager.sol";
import "@tests/mocks/MockDelegationManager.sol";
import "@tests/mocks/MockChainlinkPriceFeed.sol";
import "@tests/common/ArrayTestHelper.sol";

import "@etherfi/staking/interfaces/IStakingManager.sol";
import "@etherfi/staking/interfaces/IEtherFiNode.sol";
import "@etherfi/core/interfaces/ILiquidityPool.sol";
import "@etherfi/deposits/interfaces/IDepositAdapter.sol";
import "@etherfi/deposits/interfaces/ILiquifier.sol";
import "@etherfi/staking/EtherFiNodesManager.sol";
import "@etherfi/staking/StakingManager.sol";
import "@etherfi/staking/NodeOperatorManager.sol";
import "@etherfi/archive/RegulationsManager.sol";
import "@etherfi/staking/AuctionManager.sol";
import "@etherfi/archive/ProtocolRevenueManager.sol";
import "@etherfi/archive/BNFT.sol";
import "@etherfi/archive/TNFT.sol";
import "@etherfi/staking/EtherFiNode.sol";
import "@etherfi/governance/rate-limiting/EtherFiRateLimiter.sol";
import "@etherfi/core/LiquidityPool.sol";
import "@etherfi/deposits/Liquifier.sol";
import "@etherfi/restaking/EtherFiRestaker.sol";
import "@etherfi/core/EETH.sol";
import "@etherfi/core/WeETH.sol";
import "@etherfi/archive/membership/MembershipManager.sol";
import "@etherfi/archive/membership/MembershipNFT.sol";
import "@etherfi/archive/EarlyAdopterPool.sol";
import "@etherfi/archive/TVLOracle.sol";
import "@etherfi/utils/UUPSProxy.sol";
import "@etherfi/withdrawals/WithdrawRequestNFT.sol";
import "@etherfi/helpers/AddressProvider.sol";
import "@tests/common/DepositDataGeneration.sol";
import "@tests/common/DepositContract.sol";
import "@tests/TestERC20.sol";

import "@etherfi/archive/membership/MembershipManagerV0.sol";
import "@etherfi/oracle/EtherFiOracle.sol";
import "@etherfi/oracle/EtherFiAdmin.sol";
import "@etherfi/oracle/interfaces/IEtherFiAdmin.sol";
import "@etherfi/governance/EtherFiTimelock.sol";

import "@etherfi/archive/BucketRateLimiter.sol";
import "@etherfi/withdrawals/EtherFiRedemptionManager.sol";

import "@scripts/ContractCodeChecker.sol";
import "@scripts/Create2Factory.sol";
import "@etherfi/governance/RoleRegistry.sol";
import "@etherfi/rewards/EtherFiRewardsRouter.sol";

import "@etherfi/rewards/CumulativeMerkleRewardsDistributor.sol";
import "@scripts/deploys/Deployed.s.sol";

import "@etherfi/deposits/DepositAdapter.sol";
import "@etherfi/withdrawals/interfaces/IWeETHWithdrawAdapter.sol";
import "@etherfi/withdrawals/WeETHWithdrawAdapter.sol";
import "@etherfi/withdrawals/PriorityWithdrawalQueue.sol";
import "@etherfi/governance/Blacklister.sol";
import "@tests/common/PlaceholderImpl.sol";

/// @notice Funds a contract by sending ETH from a fresh EOA via low-level call so the target's
///         receive()/fallback runs and any accounting it does stays in sync with its balance.
///         Use instead of vm.deal whenever the target relies on receive() side effects.
function fundContract(address target, uint256 amount) {
    Vm cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address funder = address(uint160(uint256(keccak256("test.eth.funder"))));
    cheats.deal(funder, funder.balance + amount);
    cheats.prank(funder);
    (bool ok, ) = target.call{value: amount}("");
    require(ok, "fundContract: send failed");
}

/// @notice Same as fundContract, but pranks `from` instead of a generic EOA. Use when receive() is caller-gated.
function fundContractFrom(address target, uint256 amount, address from) {
    Vm cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    cheats.deal(from, from.balance + amount);
    cheats.prank(from);
    (bool ok, ) = target.call{value: amount}("");
    require(ok, "fundContractFrom: send failed");
}

contract TestSetup is Test, ContractCodeChecker, DepositDataGeneration {
    using stdStorage for StdStorage;

    event Schedule(address target, uint256 value, bytes data, bytes32 predecessor, bytes32 salt, uint256 delay);
    event Execute(address target, uint256 value, bytes data, bytes32 predecessor, bytes32 salt);
    event Transaction(address to, uint256 value, bytes data);


    uint256 public constant kwei = 10 ** 3;
    uint256 public slippageLimit = 50;

    Create2Factory immutable create2factory = Create2Factory(0x356d1B83970CeF2018F2c9337cDdb67dff5AEF99);

    TestERC20 public rETH;
    TestERC20 public wstETH;
    TestERC20 public sfrxEth;
    TestERC20 public cbEthTestERC;

    ICurvePool public cbEth_Eth_Pool;
    ICurvePool public wbEth_Eth_Pool;
    ICurvePool public stEth_Eth_Pool;

    // Chainlink stETH/ETH feed used to construct Liquifier. On mainnet this points
    // at the live aggregator; in non-fork unit tests it points at a stale-by-default mock
    // so the price-feed branch is a no-op.
    address public stEthChainlinkFeed;
    uint256 public constant LIQUIFIER_STALE_WINDOW = 24 hours;
    uint256 public constant LIQUIFIER_MAX_PRICE_DEVIATION_BPS = 500;
    // Allowed stETH/ETH depeg band (1e18-scaled) for the deposit floor / redemption ceiling guards: 1% = 1e16.
    uint256 public constant STETH_MAX_PRICE_THRESHOLD = 1e16;

    IcbETH public cbEth;
    IwBETH public wbEth;
    ILido public stEth;
    IStrategy public cbEthStrategy;
    IStrategy public wbEthStrategy;
    IStrategy public stEthStrategy;
    IEigenLayerStrategyManager public eigenLayerStrategyManager;
    IDelayedWithdrawalRouter public eigenLayerDelayedWithdrawalRouter;
    IBeaconChainOracle public beaconChainOracle;
    BeaconChainOracleMock public beaconChainOracleMock;
    IEigenPodManager public eigenLayerEigenPodManager;
    IDelegationManager public eigenLayerDelegationManager;
    IRewardsCoordinator public eigenLayerRewardsCoordinator;
    ITimelock public eigenLayerTimelock;


    ILidoWithdrawalQueue public lidoWithdrawalQueue;

    UUPSProxy public auctionManagerProxy;
    UUPSProxy public stakingManagerProxy;
    UUPSProxy public etherFiNodeManagerProxy;
    UUPSProxy public rateLimiterProxy;
    UUPSProxy public protocolRevenueManagerProxy;
    UUPSProxy public TNFTProxy;
    UUPSProxy public BNFTProxy;
    UUPSProxy public liquidityPoolProxy;
    UUPSProxy public liquifierProxy;
    UUPSProxy public etherFiRestakerProxy;
    UUPSProxy public eETHProxy;
    UUPSProxy public regulationsManagerProxy;
    UUPSProxy public weETHProxy;
    UUPSProxy public nodeOperatorManagerProxy;
    UUPSProxy public membershipManagerProxy;
    UUPSProxy public membershipNftProxy;
    UUPSProxy public withdrawRequestNFTProxy;
    UUPSProxy public etherFiRedemptionManagerProxy;
    UUPSProxy public etherFiOracleProxy;
    UUPSProxy public etherFiAdminProxy;
    UUPSProxy public cumulativeMerkleRewardsDistributorProxy;
    UUPSProxy public roleRegistryProxy;

    IDepositContract public depositContractEth2;

    DepositContract public mockDepositContractEth2;

    StakingManager public stakingManagerInstance;
    StakingManager public stakingManagerImplementation;

    AuctionManager public auctionImplementation;
    AuctionManager public auctionInstance;

    ProtocolRevenueManager public protocolRevenueManagerInstance;
    ProtocolRevenueManager public protocolRevenueManagerImplementation;

    EtherFiNodesManager public managerInstance;
    EtherFiNodesManager public managerImplementation;

    EtherFiRateLimiter public rateLimiterInstance;
    EtherFiRateLimiter public rateLimiterImplementation;

    RegulationsManager public regulationsManagerInstance;
    RegulationsManager public regulationsManagerImplementation;

    EarlyAdopterPool public earlyAdopterPoolInstance;
    AddressProvider public addressProviderInstance;
    
    RoleRegistry public roleRegistryImplementation;
    RoleRegistry public roleRegistryInstance;

    TNFT public TNFTImplementation;
    TNFT public TNFTInstance;

    BNFT public BNFTImplementation;
    BNFT public BNFTInstance;

    LiquidityPool public liquidityPoolImplementation;
    LiquidityPool public liquidityPoolInstance;

    Liquifier public liquifierImplementation;
    Liquifier public liquifierInstance;

    EtherFiRestaker public etherFiRestakerImplementation;
    EtherFiRestaker public etherFiRestakerInstance;

    CumulativeMerkleRewardsDistributor public cumulativeMerkleRewardsDistributorImplementation;
    CumulativeMerkleRewardsDistributor public cumulativeMerkleRewardsDistributorInstance;

    EETH public eETHImplementation;
    EETH public eETHInstance;

    WeETH public weEthImplementation;
    WeETH public weEthInstance;

    MembershipManagerV0 public membershipManagerImplementation;
    MembershipManagerV0 public membershipManagerInstance;

    MembershipManager public membershipManagerV1Implementation;
    MembershipManager public membershipManagerV1Instance;

    MembershipNFT public membershipNftImplementation;
    MembershipNFT public membershipNftInstance;

    WithdrawRequestNFT public withdrawRequestNFTImplementation;
    WithdrawRequestNFT public withdrawRequestNFTInstance;

    EtherFiRedemptionManager public etherFiRedemptionManagerInstance;

    NodeOperatorManager public nodeOperatorManagerImplementation;
    NodeOperatorManager public nodeOperatorManagerInstance;

    EtherFiOracle public etherFiOracleImplementation;
    EtherFiOracle public etherFiOracleInstance;

    EtherFiAdmin public etherFiAdminImplementation;
    EtherFiAdmin public etherFiAdminInstance;

    DepositAdapter public depositAdapterImplementation;
    DepositAdapter public depositAdapterInstance;

    IWeETHWithdrawAdapter public weEthWithdrawAdapterInstance;
    IWeETHWithdrawAdapter public weEthWithdrawAdapterImplementation;

    PriorityWithdrawalQueue public priorityQueueImplementation;
    PriorityWithdrawalQueue public priorityQueueInstance;

    Blacklister public blacklisterImplementation;
    Blacklister public blacklisterInstance;

    EtherFiRewardsRouter public etherFiRewardsRouterInstance = EtherFiRewardsRouter(payable(0x73f7b1184B5cD361cC0f7654998953E2a251dd58));

    EtherFiNode public node;
    address public treasuryInstance;

    TVLOracle tvlOracle;

    EtherFiTimelock public etherFiTimelockInstance;
    BucketRateLimiter public bucketRateLimiter;

    Deployed public deployed;

    bool public shouldSetupRoleRegistry = true;

    bytes32 root;
    bytes32 rootMigration;
    bytes32 rootMigration2;

    uint64[] public requiredEapPointsPerEapDeposit;

    bytes32 termsAndConditionsHash = keccak256("TERMS AND CONDITIONS");

    bytes32[] public whiteListedAddresses;
    bytes32[] public dataForVerification;
    bytes32[] public dataForVerification2;

    // IStakingManager.DepositData public test_data;
    // IStakingManager.DepositData public test_data_2;

    address owner = vm.addr(1);
    address alice = vm.addr(2);
    address bob = vm.addr(3);
    address chad = vm.addr(4);
    address dan = vm.addr(5);
    address elvis = vm.addr(6);
    address greg = vm.addr(7);
    address henry = vm.addr(8);
    address liquidityPool = vm.addr(9);
    address shonee = vm.addr(1200);
    address jess = vm.addr(1201);
    address tom = vm.addr(1202);
    address committeeMember = address(0x12582A27E5e19492b4FcD194a60F8f5e1aa31B0F);
    address timelock = address(0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761);
    address buybackWallet = address(0x2f5301a3D59388c509C65f8698f521377D41Fd0F);
    address admin;
    address superAdmin;

    address[] public actors;
    address[] public bnftHoldersArray;
    uint256[] public whitelistIndices;

    bytes aliceIPFSHash = "AliceIPFS";
    bytes _ipfsHash = "ipfsHash";

    bytes32 zeroRoot = 0x0000000000000000000000000000000000000000000000000000000000000000;
    bytes32[] zeroProof;

    IEtherFiOracle.OracleReport reportAtPeriod2A;
    IEtherFiOracle.OracleReport reportAtPeriod2B;
    IEtherFiOracle.OracleReport reportAtPeriod2C;
    IEtherFiOracle.OracleReport reportAtPeriod3;
    IEtherFiOracle.OracleReport reportAtPeriod3A;
    IEtherFiOracle.OracleReport reportAtPeriod3B;
    IEtherFiOracle.OracleReport reportAtPeriod4;
    IEtherFiOracle.OracleReport reportAtSlot3071;
    IEtherFiOracle.OracleReport reportAtSlot4287;

    int256 slotsPerEpoch = 32;
    int256 secondsPerSlot = 12;
    uint32 genesisSlotTimestamp;

    // enum for fork options
    uint8 TESTNET_FORK = 1;
    uint8 MAINNET_FORK = 2;

    struct TimelockTransactionInput {
        address target;
        uint256 value;
        bytes data;
        bytes32 predecessor;
        bytes32 salt;
        uint256 delay;
    }


    // initialize a fork in which fresh contracts are deployed
    // and initialized to the same state as the unit tests.
    function initializeTestingFork(uint8 forkEnum) public {

        if (forkEnum == MAINNET_FORK) {
            vm.selectFork(vm.createFork(vm.envString("MAINNET_RPC_URL")));

            cbEth_Eth_Pool = ICurvePool(0x5FAE7E604FC3e24fd43A72867ceBaC94c65b404A);
            wbEth_Eth_Pool = ICurvePool(0xBfAb6FA95E0091ed66058ad493189D2cB29385E6);
            stEth_Eth_Pool = ICurvePool(0xDC24316b9AE028F1497c275EB9192a3Ea0f67022);
            cbEth = IcbETH(0xBe9895146f7AF43049ca1c1AE358B0541Ea49704);
            wbEth = IwBETH(0xa2E3356610840701BDf5611a53974510Ae27E2e1);
            stEth = ILido(0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84);
            cbEthStrategy = IStrategy(0x54945180dB7943c0ed0FEE7EdaB2Bd24620256bc);
            wbEthStrategy = IStrategy(0x7CA911E83dabf90C90dD3De5411a10F1A6112184);
            stEthStrategy = IStrategy(0x93c4b944D05dfe6df7645A86cd2206016c51564D);
            lidoWithdrawalQueue = ILidoWithdrawalQueue(0x889edC2eDab5f40e902b864aD4d7AdE8E412F9B1);
            stEthChainlinkFeed = 0x86392dC19c0b719886221c78AB11eb8Cf5c52812;

            eigenLayerStrategyManager = IEigenLayerStrategyManager(0x858646372CC42E1A627fcE94aa7A7033e7CF075A);
            eigenLayerEigenPodManager = IEigenPodManager(0x91E677b07F7AF907ec9a428aafA9fc14a0d3A338);
            eigenLayerDelegationManager = IDelegationManager(0x39053D51B77DC0d36036Fc1fCc8Cb819df8Ef37A);
            eigenLayerDelayedWithdrawalRouter = IDelayedWithdrawalRouter(0x7Fe7E9CC0F274d2435AD5d56D5fa73E47F6A23D8);
            eigenLayerTimelock = ITimelock(0xA6Db1A8C5a981d1536266D2a393c5F8dDb210EAF);

        } else if (forkEnum == TESTNET_FORK) {
            vm.selectFork(vm.createFork(vm.envString("TESTNET_RPC_URL")));

            // cbEth_Eth_Pool = ICurvePool(0x5FAE7E604FC3e24fd43A72867ceBaC94c65b404A);
            // wbEth_Eth_Pool = ICurvePool(0xBfAb6FA95E0091ed66058ad493189D2cB29385E6);
            stEth_Eth_Pool = ICurvePool(0xDC24316b9AE028F1497c275EB9192a3Ea0f67022);
            // cbEth = IcbETH(0xBe9895146f7AF43049ca1c1AE358B0541Ea49704);
            // wbEth = IwBETH(0xa2E3356610840701BDf5611a53974510Ae27E2e1);
            stEth = ILido(0x3F1c547b21f65e10480dE3ad8E19fAAC46C95034 );
            // cbEthStrategy = IStrategy(0x54945180dB7943c0ed0FEE7EdaB2Bd24620256bc);
            // wbEthStrategy = IStrategy(0x7CA911E83dabf90C90dD3De5411a10F1A6112184);
            stEthStrategy = IStrategy(0x7D704507b76571a51d9caE8AdDAbBFd0ba0e63d3);
            lidoWithdrawalQueue = ILidoWithdrawalQueue(0x889edC2eDab5f40e902b864aD4d7AdE8E412F9B1);

            eigenLayerStrategyManager = IEigenLayerStrategyManager(0xdfB5f6CE42aAA7830E94ECFCcAd411beF4d4D5b6);
            eigenLayerEigenPodManager = IEigenPodManager(0x30770d7E3e71112d7A6b7259542D1f680a70e315);
            eigenLayerDelegationManager = IDelegationManager(0xA44151489861Fe9e3055d95adC98FbD462B948e7);
            eigenLayerTimelock = ITimelock(0xcF19CE0561052a7A7Ff21156730285997B350A7D);
        } else {
            revert("Unimplemented fork");
        }

        setUpTests();
    }

    function initializeRealisticFork(uint8 forkEnum) public {
        initializeRealisticForkWithBlock(forkEnum, 0);
    }

    // initialize a fork which inherits the exact contracts, addresses, and state of
    // the associated network. This allows you to realistically test new transactions against
    // testnet or mainnet.
    //
    // To use a custom RPC (e.g., Tenderly VNET), set FORK_RPC_URL:
    //   FORK_RPC_URL=https://your-rpc-url forge test
    function initializeRealisticForkWithBlock(uint8 forkEnum, uint256 blockNo) public {
        deployed = new Deployed();
        // Make the locally-deployed Deployed helper persistent so it is accessible
        // after vm.selectFork switches to the mainnet fork.
        vm.makePersistent(address(deployed));
        if (forkEnum == MAINNET_FORK) {
            // Use FORK_RPC_URL if set, otherwise fall back to MAINNET_RPC_URL
            string memory rpcUrl = vm.envOr("FORK_RPC_URL", vm.envString("MAINNET_RPC_URL"));
            if (blockNo == 0) {
                vm.selectFork(vm.createFork(rpcUrl));
            }
            else {
                vm.selectFork(vm.createFork(rpcUrl, blockNo));
            }
            addressProviderInstance = AddressProvider(address(0x8487c5F8550E3C3e7734Fe7DCF77DB2B72E4A848));
            owner = addressProviderInstance.getContractAddress("EtherFiTimelock");
            admin = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;


            cbEth_Eth_Pool = ICurvePool(0x5FAE7E604FC3e24fd43A72867ceBaC94c65b404A);
            wbEth_Eth_Pool = ICurvePool(0xBfAb6FA95E0091ed66058ad493189D2cB29385E6);
            stEth_Eth_Pool = ICurvePool(0xDC24316b9AE028F1497c275EB9192a3Ea0f67022);
            cbEth = IcbETH(0xBe9895146f7AF43049ca1c1AE358B0541Ea49704);
            wbEth = IwBETH(0xa2E3356610840701BDf5611a53974510Ae27E2e1);
            stEth = ILido(0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84);
            cbEthStrategy = IStrategy(0x54945180dB7943c0ed0FEE7EdaB2Bd24620256bc);
            wbEthStrategy = IStrategy(0x7CA911E83dabf90C90dD3De5411a10F1A6112184);
            stEthStrategy = IStrategy(0x93c4b944D05dfe6df7645A86cd2206016c51564D);
            lidoWithdrawalQueue = ILidoWithdrawalQueue(0x889edC2eDab5f40e902b864aD4d7AdE8E412F9B1);
            stEthChainlinkFeed = 0x86392dC19c0b719886221c78AB11eb8Cf5c52812;

            eigenLayerStrategyManager = IEigenLayerStrategyManager(0x858646372CC42E1A627fcE94aa7A7033e7CF075A);
            eigenLayerEigenPodManager = IEigenPodManager(0x91E677b07F7AF907ec9a428aafA9fc14a0d3A338);
            eigenLayerDelegationManager = IDelegationManager(0x39053D51B77DC0d36036Fc1fCc8Cb819df8Ef37A);
            eigenLayerRewardsCoordinator = IRewardsCoordinator(0x7750d328b314EfFa365A0402CcfD489B80B0adda);

            eigenLayerTimelock = ITimelock(0xA6Db1A8C5a981d1536266D2a393c5F8dDb210EAF);
            depositAdapterInstance = DepositAdapter(payable(deployed.DEPOSIT_ADAPTER()));

            membershipManagerV1Instance = MembershipManager(payable(deployed.MEMBERSHIP_MANAGER()));

        } else if (forkEnum == TESTNET_FORK) {
            vm.selectFork(vm.createFork(vm.envString("TESTNET_RPC_URL")));
            addressProviderInstance = AddressProvider(address(0x7c5EB0bE8af2eDB7461DfFa0Fd2856b3af63123e));
            owner = 0xD0d7F8a5a86d8271ff87ff24145Cf40CEa9F7A39;
            admin = 0xD0d7F8a5a86d8271ff87ff24145Cf40CEa9F7A39;

            // cbEth_Eth_Pool = ICurvePool(0x5FAE7E604FC3e24fd43A72867ceBaC94c65b404A);
            // wbEth_Eth_Pool = ICurvePool(0xBfAb6FA95E0091ed66058ad493189D2cB29385E6);
            stEth_Eth_Pool = ICurvePool(0xDC24316b9AE028F1497c275EB9192a3Ea0f67022);
            // cbEth = IcbETH(0xBe9895146f7AF43049ca1c1AE358B0541Ea49704);
            // wbEth = IwBETH(0xa2E3356610840701BDf5611a53974510Ae27E2e1);
            stEth = ILido(0x3F1c547b21f65e10480dE3ad8E19fAAC46C95034 );
            // cbEthStrategy = IStrategy(0x54945180dB7943c0ed0FEE7EdaB2Bd24620256bc);
            // wbEthStrategy = IStrategy(0x7CA911E83dabf90C90dD3De5411a10F1A6112184);
            stEthStrategy = IStrategy(0x7D704507b76571a51d9caE8AdDAbBFd0ba0e63d3);
            lidoWithdrawalQueue = ILidoWithdrawalQueue(0x889edC2eDab5f40e902b864aD4d7AdE8E412F9B1);

            eigenLayerStrategyManager = IEigenLayerStrategyManager(0xdfB5f6CE42aAA7830E94ECFCcAd411beF4d4D5b6);
            eigenLayerEigenPodManager = IEigenPodManager(0x30770d7E3e71112d7A6b7259542D1f680a70e315);
            eigenLayerDelegationManager = IDelegationManager(0xA44151489861Fe9e3055d95adC98FbD462B948e7);
            eigenLayerRewardsCoordinator == IRewardsCoordinator(0x7750d328b314EfFa365A0402CcfD489B80B0adda);
            eigenLayerTimelock = ITimelock(0xcF19CE0561052a7A7Ff21156730285997B350A7D);

        } else {
            revert("Unimplemented fork");
        }

        //  grab all addresses from address manager and override global testing variables
        regulationsManagerInstance = RegulationsManager(addressProviderInstance.getContractAddress("RegulationsManager"));
        managerInstance = EtherFiNodesManager(payable(addressProviderInstance.getContractAddress("EtherFiNodesManager")));
        liquidityPoolInstance = LiquidityPool(payable(addressProviderInstance.getContractAddress("LiquidityPool")));
        eETHInstance = EETH(addressProviderInstance.getContractAddress("EETH"));
        weEthInstance = WeETH(addressProviderInstance.getContractAddress("WeETH"));
        membershipNftInstance = MembershipNFT(addressProviderInstance.getContractAddress("MembershipNFT"));
        auctionInstance = AuctionManager(addressProviderInstance.getContractAddress("AuctionManager"));
        stakingManagerInstance = StakingManager(addressProviderInstance.getContractAddress("StakingManager"));
        TNFTInstance = TNFT(addressProviderInstance.getContractAddress("TNFT"));
        BNFTInstance = BNFT(addressProviderInstance.getContractAddress("BNFT"));
        nodeOperatorManagerInstance = NodeOperatorManager(addressProviderInstance.getContractAddress("NodeOperatorManager"));
        node = EtherFiNode(payable(addressProviderInstance.getContractAddress("EtherFiNode")));
        earlyAdopterPoolInstance = EarlyAdopterPool(payable(addressProviderInstance.getContractAddress("EarlyAdopterPool")));
        withdrawRequestNFTInstance = WithdrawRequestNFT(payable(addressProviderInstance.getContractAddress("WithdrawRequestNFT")));
        liquifierInstance = Liquifier(payable(addressProviderInstance.getContractAddress("Liquifier")));
        etherFiTimelockInstance = EtherFiTimelock(payable(addressProviderInstance.getContractAddress("EtherFiTimelock")));
        etherFiAdminInstance = EtherFiAdmin(payable(addressProviderInstance.getContractAddress("EtherFiAdmin")));
        etherFiOracleInstance = EtherFiOracle(payable(addressProviderInstance.getContractAddress("EtherFiOracle")));
        roleRegistryInstance = RoleRegistry(addressProviderInstance.getContractAddress("RoleRegistry"));
        rateLimiterInstance = EtherFiRateLimiter(0x6C7c54cfC2225fA985cD25F04d923B93c60a02F8);
        treasuryInstance = 0x0c83EAe1FE72c390A02E426572854931EefF93BA;
        etherFiRestakerInstance = EtherFiRestaker(payable(address(0x1B7a4C3797236A1C37f8741c0Be35c2c72736fFf)));
        cumulativeMerkleRewardsDistributorInstance = CumulativeMerkleRewardsDistributor(payable(0x9A8c5046a290664Bf42D065d33512fe403484534));
        weEthWithdrawAdapterInstance = IWeETHWithdrawAdapter(deployed.WEETH_WITHDRAW_ADAPTER());
        etherFiRedemptionManagerInstance = EtherFiRedemptionManager(payable(address(liquidityPoolInstance.etherFiRedemptionManager())));

        // NOTE: Do NOT upgrade RoleRegistry yet. The currently deployed proxies
        // (StakingManager, EtherFiRedemptionManager, EtherFiRateLimiter, ...)
        // authorize upgrades via `roleRegistry.onlyProtocolUpgrader`, which was
        // removed from the new RoleRegistry impl. Upgrading RoleRegistry first
        // would bork every subsequent `upgradeTo` against the live impls. The
        // RoleRegistry swap + role grants happen AFTER the proxy upgrades below.

        // Deploy a fresh Blacklister on the fork — mainnet does not yet have one
        // deployed, but any upgraded impl now expects it as an immutable.
        blacklisterImplementation = new Blacklister(address(roleRegistryInstance));
        blacklisterInstance = Blacklister(address(new UUPSProxy(address(blacklisterImplementation), abi.encodeWithSelector(Blacklister.initialize.selector))));

        // Deploy PriorityWithdrawalQueue for fork testing (mainnet LP has immutable address(0) for this)
        PriorityWithdrawalQueue priorityQueueImplementation = new PriorityWithdrawalQueue(address(liquidityPoolInstance), address(eETHInstance), address(weEthInstance), address(blacklisterInstance), address(roleRegistryInstance), 1 hours);
        UUPSProxy priorityQueueProxy = new UUPSProxy(
            address(priorityQueueImplementation),
            abi.encodeWithSelector(PriorityWithdrawalQueue.initialize.selector)
        );
        priorityQueueInstance = PriorityWithdrawalQueue(payable(address(priorityQueueProxy)));

        // Also pre-upgrade the LIVE mainnet PriorityWithdrawalQueue proxy: a handful
        // of integration tests dereference its deployed address directly and try to
        // upgrade it themselves AFTER initializeRealisticFork has swapped RoleRegistry.
        // Doing it here (before that swap) lets the legacy `onlyProtocolUpgrader`
        // auth path succeed.
        address mainnetPwqProxy = deployed.PRIORITY_WITHDRAWAL_QUEUE();
        if (mainnetPwqProxy.code.length > 0) {
            // Use the same impl bytecode as the fresh proxy above so subsequent
            // upgradeTo calls in tests are no-ops storage-wise.
            vm.prank(roleRegistryInstance.owner());
            PriorityWithdrawalQueue(payable(mainnetPwqProxy)).upgradeTo(address(priorityQueueImplementation));
        }

        // Upgrade StakingManager on the fork so it uses the consolidated role model
        // (the on-chain impl still calls PROTOCOL_PAUSER, which the upgraded RoleRegistry
        // no longer exposes). Preserve the existing beacon by reading it off the proxy
        // before upgrading.
        address existingBeacon = stakingManagerInstance.getEtherFiNodeBeacon();
        // Use the real beacon-chain deposit contract on mainnet forks so callers
        // that go all the way through createBeaconValidators can deposit ETH.
        address stakingDepositContract = 0x00000000219ab540356cBB839Cbe05303d7705Fa;
        address newSmImpl = address(new StakingManager(
            address(liquidityPoolInstance),
            address(managerInstance),
            stakingDepositContract,
            address(auctionInstance),
            existingBeacon,
            address(roleRegistryInstance)
        ));
        vm.prank(roleRegistryInstance.owner());
        stakingManagerInstance.upgradeTo(newSmImpl);

        // Upgrade EtherFiRedemptionManager on the fork for the same reason — the
        // on-chain impl still references roles that the upgraded RoleRegistry no
        // longer exposes (e.g. PROTOCOL_PAUSER). Match the on-chain max-cap
        // immutables (10_000 across the board) so fork tests keep working.
        address newRedemptionImpl = address(new EtherFiRedemptionManager(
            IEtherFiRedemptionManager.ConstructorAddresses({
                liquidityPool: address(liquidityPoolInstance),
                eEth: address(eETHInstance),
                weEth: address(weEthInstance),
                treasury: address(treasuryInstance),
                roleRegistry: address(roleRegistryInstance),
                etherFiRestaker: address(etherFiRestakerInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance),
                blacklister: address(blacklisterInstance),
                stEthPriceFeed: stEthChainlinkFeed
            }),
            10_000,
            10_000,
            10_000,
            LIQUIFIER_STALE_WINDOW,
            STETH_MAX_PRICE_THRESHOLD
        ));
        vm.prank(roleRegistryInstance.owner());
        etherFiRedemptionManagerInstance.upgradeTo(newRedemptionImpl);

        // Upgrade EtherFiRateLimiter on the fork — the on-chain impl still checks
        // ETHERFI_RATE_LIMITER_ADMIN_ROLE, which the consolidated role model no
        // longer uses, and predates the per-address bucket immutables.
        address newRateLimiterImpl = address(new EtherFiRateLimiter(address(roleRegistryInstance), address(eETHInstance), address(weEthInstance)));
        vm.prank(roleRegistryInstance.owner());
        rateLimiterInstance.upgradeTo(newRateLimiterImpl);

        // Upgrade DepositAdapter on the fork so tests exercise the post-refactor
        // custom-error reverts instead of the still-deployed string-revert impl.
        // Preserve the live token immutables (wETH/stETH/wstETH) by reading them
        // off the deployed proxy — these are needed by the deposit paths, and the
        // values differ per fork (mainnet vs testnet).
        address newDepositAdapterImpl = address(new DepositAdapter(
            IDepositAdapter.ConstructorAddresses({
                liquidityPool: address(liquidityPoolInstance),
                liquifier: address(liquifierInstance),
                weETH: address(weEthInstance),
                eETH: address(eETHInstance),
                wETH: address(depositAdapterInstance.wETH()),
                stETH: address(depositAdapterInstance.stETH()),
                wstETH: address(depositAdapterInstance.wstETH()),
                blacklister: address(blacklisterInstance),
                roleRegistry: address(roleRegistryInstance)
            })
        ));
        vm.prank(roleRegistryInstance.owner());
        depositAdapterInstance.upgradeTo(newDepositAdapterImpl);

        // Upgrade LiquidityPool — deployed impl uses `onlyProtocolUpgrader`,
        // which the new RoleRegistry impl no longer exposes. Doing this swap
        // before the RoleRegistry upgrade lets the legacy auth path succeed;
        // afterwards the new impl's `onlyUpgradeTimelock` takes over (and we
        // grant the role to relevant addresses below).
        address newLpImpl = address(new LiquidityPool(
            ILiquidityPool.ConstructorAddresses({
                stakingManager: address(stakingManagerInstance),
                nodesManager: address(managerInstance),
                eETH: address(eETHInstance),
                withdrawRequestNFT: address(withdrawRequestNFTInstance),
                liquifier: address(liquifierInstance),
                etherFiRedemptionManager: address(etherFiRedemptionManagerInstance),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance),
                blacklister: address(blacklisterInstance),
                etherFiAdminContract: address(etherFiAdminInstance)
            })
        ));
        vm.prank(roleRegistryInstance.owner());
        liquidityPoolInstance.upgradeTo(newLpImpl);

        // Upgrade WeETHWithdrawAdapter alongside the pool so fork tests can reach requestWithdrawBatch.
        // The live adapter keeps working without it: requestWithdraw still returns a single uint256. Done before the
        // RoleRegistry swap: at older pinned blocks the live adapter authorizes through onlyProtocolUpgrader.
        address newWeEthWithdrawAdapterImpl = address(new WeETHWithdrawAdapter(
            address(weEthInstance),
            address(eETHInstance),
            address(liquidityPoolInstance),
            address(roleRegistryInstance),
            address(blacklisterInstance)
        ));
        vm.prank(roleRegistryInstance.owner());
        WeETHWithdrawAdapter(address(weEthWithdrawAdapterInstance)).upgradeTo(newWeEthWithdrawAdapterImpl);

        // Upgrade WithdrawRequestNFT — legacy `_authorizeUpgrade` is `onlyOwner`,
        // so the call path is independent of RoleRegistry, but we still need the
        // new impl in place for the consolidated role checks elsewhere.
        address newWrnImpl = address(new WithdrawRequestNFT(
            address(liquidityPoolInstance),
            address(roleRegistryInstance),
            address(blacklisterInstance),
            address(etherFiAdminInstance)
        ));
        vm.prank(roleRegistryInstance.owner());
        withdrawRequestNFTInstance.upgradeTo(newWrnImpl);

        // Upgrade EtherFiNodesManager — deployed impl uses `onlyProtocolUpgrader`.
        address newManagerImpl = address(new EtherFiNodesManager(
            address(stakingManagerInstance),
            address(roleRegistryInstance),
            address(rateLimiterInstance)
        ));
        vm.prank(roleRegistryInstance.owner());
        managerInstance.upgradeTo(newManagerImpl);

        // Upgrade EtherFiAdmin — deployed impl uses `onlyProtocolUpgrader`. Tests
        // that re-upgrade it later via `_upgradeOracleAndAdminForFork` will then
        // route through the new impl's `onlyUpgradeTimelock`, which we grant
        // below.
        address newAdminImpl = address(new EtherFiAdmin(
            IEtherFiAdmin.ConstructorAddresses({
                etherFiOracle: address(etherFiOracleInstance),
                stakingManager: address(stakingManagerInstance),
                auctionManager: address(auctionInstance),
                etherFiNodesManager: address(managerInstance),
                liquidityPool: address(liquidityPoolInstance),
                withdrawRequestNft: address(withdrawRequestNFTInstance),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance)
            }),
            10_000, 1_000, 7200,
            100_000 ether, 1000
        ));
        vm.prank(roleRegistryInstance.owner());
        etherFiAdminInstance.upgradeTo(newAdminImpl);

        // Upgrade WeETH — deployed impl uses `onlyProtocolUpgrader`. Tests that
        // call `setUpLiquifier` later re-upgrade weETH via `_upgrade_weETH`; pre-
        // upgrading here ensures that path uses the new impl's `onlyUpgradeTimelock`
        // (granted to `owner` below) instead of the removed legacy selector.
        address newWeETHImpl = address(new WeETH(
            address(eETHInstance),
            address(liquidityPoolInstance),
            address(roleRegistryInstance),
            address(blacklisterInstance)
        ));
        vm.prank(roleRegistryInstance.owner());
        weEthInstance.upgradeTo(newWeETHImpl);

        // Upgrade Liquifier — legacy `_authorizeUpgrade` is `onlyOwner`, but we
        // pre-upgrade here so the rest of the suite sees the new impl consistently.
        // Need a price feed; mirror the defensive default from `setUpLiquifier`
        // in case fork-specific wiring hasn't been set up yet.
        if (stEthChainlinkFeed == address(0)) {
            stEthChainlinkFeed = address(new MockChainlinkPriceFeed(int256(1 ether), 0));
        }
        address newLiquifierImpl = address(new Liquifier(
            ILiquifier.ConstructorAddresses({
                liquidityPool: address(liquidityPoolInstance),
                lidoWithdrawalQueue: address(lidoWithdrawalQueue),
                lido: address(stEth),
                stEth_Eth_Pool: address(stEth_Eth_Pool),
                roleRegistry: address(roleRegistryInstance),
                stEthPriceFeed: stEthChainlinkFeed,
                blacklister: address(blacklisterInstance),
                etherfiRestaker: address(etherFiRestakerInstance),
                l1SyncPool: address(0xA6)
            }),
            100,
            LIQUIFIER_STALE_WINDOW,
            LIQUIFIER_MAX_PRICE_DEVIATION_BPS,
            STETH_MAX_PRICE_THRESHOLD
        ));
        vm.prank(roleRegistryInstance.owner());
        liquifierInstance.upgradeTo(newLiquifierImpl);

        // Now that every live proxy that authorizes upgrades through the legacy
        // `onlyProtocolUpgrader` path has been swapped to the new impl, it's
        // safe to upgrade RoleRegistry. After this point, `onlyProtocolUpgrader`
        // no longer exists; any further proxy upgrade must use UPGRADE_TIMELOCK_ROLE
        // via `onlyUpgradeTimelock`.
        // Deploy the new impl BEFORE pranking: a `new` inside the upgradeTo
        // argument is a CREATE that would consume the single-shot vm.prank,
        // leaving upgradeTo to run as the test contract (Ownable revert).
        address newRoleRegistryImpl = address(new RoleRegistry(address(0xdead)));
        vm.prank(roleRegistryInstance.owner());
        roleRegistryInstance.upgradeTo(newRoleRegistryImpl);

        // Resolve role identifiers before vm.prank — every interleaved external
        // call would otherwise consume the prank before grantRole executes.
        bytes32 _operatingMultisigRole = roleRegistryInstance.OPERATION_MULTISIG_ROLE();
        bytes32 _operatingTimelockRole = roleRegistryInstance.OPERATION_TIMELOCK_ROLE();
        bytes32 _upgradeTimelockRole = roleRegistryInstance.UPGRADE_TIMELOCK_ROLE();
        bytes32 _housekeepingRole = roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE();
        bytes32 _guardianRole = roleRegistryInstance.GUARDIAN_ROLE();
        bytes32 _superGuardianRole = roleRegistryInstance.SUPER_GUARDIAN_ROLE();
        address _roleRegOwner = roleRegistryInstance.owner();
        address _operatingTimelockAddr = deployed.OPERATING_TIMELOCK();
        vm.startPrank(_roleRegOwner);
        roleRegistryInstance.grantRole(_operatingMultisigRole, _roleRegOwner);
        // `_authorizeUpgrade` now defers to `onlyUpgradeTimelock`, which checks
        // UPGRADE_TIMELOCK_ROLE. Grant it to every proxy owner address that
        // realistic-fork tests prank as for an upgradeTo call.
        roleRegistryInstance.grantRole(_upgradeTimelockRole, _roleRegOwner);
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(_upgradeTimelockRole, owner);

        // Operational roles for test setUps. Pre-consolidation, these
        // call paths were gated by per-contract admin maps or by addresses
        // that previously held legacy admin roles. The consolidated model
        // routes them through OPERATION_TIMELOCK / OPERATION_MULTISIG, so we
        // mirror that historical access for the addresses tests prank as.
        // Note: HOUSEKEEPING / GUARDIAN are intentionally NOT granted here —
        // tests for sweepFunds & friends rely on `admin` lacking them. The 26Q2
        // upgrade (mainnet block 25533308) granted both to the operating multisig,
        // which is `admin` on this fork, so revoke them to restore that assumption.
        roleRegistryInstance.revokeRole(_housekeepingRole, admin);
        roleRegistryInstance.revokeRole(_guardianRole, admin);
        roleRegistryInstance.grantRole(_operatingTimelockRole, owner);
        roleRegistryInstance.grantRole(_operatingTimelockRole, alice);
        roleRegistryInstance.grantRole(_operatingTimelockRole, admin);
        roleRegistryInstance.grantRole(_operatingTimelockRole, _operatingTimelockAddr);
        roleRegistryInstance.grantRole(_operatingMultisigRole, owner);
        roleRegistryInstance.grantRole(_operatingMultisigRole, alice);
        roleRegistryInstance.grantRole(_operatingMultisigRole, admin);
        roleRegistryInstance.grantRole(_operatingMultisigRole, _operatingTimelockAddr);
        // unpause()/unpauseUntil() are gated by SUPER_GUARDIAN; mirror the addresses tests unpause as.
        roleRegistryInstance.grantRole(_superGuardianRole, owner);
        roleRegistryInstance.grantRole(_superGuardianRole, alice);
        roleRegistryInstance.grantRole(_superGuardianRole, admin);
        vm.stopPrank();

        // The freshly-upgraded LP introduces `minWithdrawAmount`/`maxWithdrawAmount`
        // gates that weren't part of the deployed impl. Their default storage
        // values are zero, which would reject every `requestWithdraw`. Set sane
        // bounds here so generic fork tests don't trip the new checks. Tests
        // that want to exercise the gates can override.
        vm.startPrank(_roleRegOwner);
        liquidityPoolInstance.setMaxWithdrawAmount(1000 ether);
        liquidityPoolInstance.setMinWithdrawAmount(0.001 ether);
        vm.stopPrank();

        // PR #385: disable the new per-rebase caps for generic fork tests (some rebase a
        // few % of TVL, above the 25bps default). Dedicated tests set explicit values.
        vm.startPrank(admin);
        etherFiAdminInstance.setMaxNegativeRebaseBps(10_000);
        vm.stopPrank();

        // Run the one-shot escrow migration so `requestWithdraw` / `withdraw`
        // (both gated by `escrowMigrationCompleted`) function on the upgraded
        // LP. Idempotent: skip if already complete.
        if (!liquidityPoolInstance.escrowMigrationCompleted()) {
            vm.prank(_roleRegOwner);
            liquidityPoolInstance.initializeOnUpgradeV2();
        }

        // Push the share-rate-freeze sentinel checkpoint that the new WRNFT
        // `finalizeRequests` guard requires post-upgrade. Idempotent: skip if
        // already pushed (length != 0 reverts AlreadyInitialized).
        vm.prank(_roleRegOwner);
        try withdrawRequestNFTInstance.initializeShareRateFreezeUpgrade() {} catch {}

        // The upgraded WeETH/EETH still have global MINT/BURN circuit-breaker
        // buckets (plus the new opt-in per-address buckets for transfers).
        // Bootstrap MINT/BURN at unbounded capacity on the fork so generic
        // tests don't revert UnknownLimit. Pranked as `owner` which holds
        // OPERATION_TIMELOCK_ROLE in the upgraded role model.
        vm.startPrank(owner);
        _setupGlobalMintBurnBuckets();
        vm.stopPrank();
    }

    function updateShouldSetRoleRegistry(bool shouldSetup) public {
        shouldSetupRoleRegistry = shouldSetup;
    }

    function setUpLiquifier(uint8 forkEnum) internal {
        // Defensive default: realistic-fork paths skip setUpTests, so fall back to a stale
        // mock when no fork-specific feed has been wired in.
        if (stEthChainlinkFeed == address(0)) {
            stEthChainlinkFeed = address(new MockChainlinkPriceFeed(int256(1 ether), 0));
        }

        // Upgrade Liquifier BEFORE swapping RoleRegistry: the live Liquifier impl
        // still authorizes upgrades through `onlyProtocolUpgrader`, which the new
        // RoleRegistry impl no longer exposes. `roleRegistryInstance.owner()` matches
        // RoleRegistry.owner() on mainnet, so the OLD impl's owner check passes.
        if (forkEnum == MAINNET_FORK || forkEnum == TESTNET_FORK) {
            // Deploy the new impl BEFORE pranking — see note above; the inlined
            // `new` would otherwise consume the single-shot vm.prank.
            address newLiquifierImpl = address(new Liquifier(ILiquifier.ConstructorAddresses({
                liquidityPool: address(liquidityPoolInstance),
                lidoWithdrawalQueue: address(lidoWithdrawalQueue),
                lido: address(stEth),
                stEth_Eth_Pool: address(stEth_Eth_Pool),
                roleRegistry: address(roleRegistryInstance),
                stEthPriceFeed: stEthChainlinkFeed,
                blacklister: address(blacklisterInstance),
                etherfiRestaker: address(etherFiRestakerInstance),
                l1SyncPool: address(0xA6)
            }), 100, LIQUIFIER_STALE_WINDOW, LIQUIFIER_MAX_PRICE_DEVIATION_BPS, STETH_MAX_PRICE_THRESHOLD));
            vm.prank(roleRegistryInstance.owner());
            liquifierInstance.upgradeTo(newLiquifierImpl);
        }

        // Now swap RoleRegistry and grant roles used by tests.
        vm.startPrank(roleRegistryInstance.owner());
        if (forkEnum == MAINNET_FORK || forkEnum == TESTNET_FORK) {
            roleRegistryInstance.upgradeTo(address(new RoleRegistry(address(0xdead))));
        }
        roleRegistryInstance.grantRole(roleRegistryInstance.UPGRADE_TIMELOCK_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), alice);
        vm.stopPrank();

        vm.startPrank(owner);

        address impl = address(new BucketRateLimiter());
        bucketRateLimiter = BucketRateLimiter(address(new UUPSProxy(impl, "")));
        bucketRateLimiter.initialize();
        vm.stopPrank();

        vm.startPrank(roleRegistryInstance.owner());
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), owner);
        vm.stopPrank();

        vm.startPrank(owner);
        bucketRateLimiter.updateConsumer(address(liquifierInstance));
        bucketRateLimiter.setCapacity(40 ether);
        bucketRateLimiter.setRefillRatePerSecond(1 ether);

        vm.warp(block.timestamp + 1 days);

        // liquifierInstance.initializeRateLimiter(address(bucketRateLimiter));

        deployEtherFiRestaker();
        vm.stopPrank();
        _upgrade_weETH();

    }

    function deployEtherFiRestaker() internal {
        etherFiRestakerImplementation = new EtherFiRestaker(
            address(liquidityPoolInstance),
            address(liquifierInstance),
            address(eigenLayerRewardsCoordinator),
            address(etherFiRedemptionManagerInstance),
            address(roleRegistryInstance),
            address(rateLimiterInstance),
            address(eigenLayerStrategyManager),
            address(eigenLayerDelegationManager)
        );
        // Upgrade in place so the address matches Liquifier's immutable etherfiRestaker.
        // _authorizeUpgrade now defers to RoleRegistry.onlyProtocolUpgrader, which checks
        // the RoleRegistry owner — not the proxy's own owner (which may be zero in fork tests).
        vm.stopPrank();
        vm.prank(roleRegistryInstance.owner());
        etherFiRestakerInstance.upgradeTo(address(etherFiRestakerImplementation));
        vm.startPrank(owner);
    }

    function setUpTests() internal {
        vm.startPrank(owner);

        admin = alice;

        mockDepositContractEth2 = new DepositContract();
        depositContractEth2 = IDepositContract(address(mockDepositContractEth2));

        // Deploy Contracts and Proxies
        treasuryInstance = vm.addr(999999999);

        // =====================================================================
        // Phase 1: deploy infrastructure with no circular deps
        // =====================================================================

        // =====================================================================
        // Phase 1: deploy infrastructure with no circular deps
        // =====================================================================

        roleRegistryImplementation = new RoleRegistry(address(0xdead));
        roleRegistryProxy = new UUPSProxy(address(roleRegistryImplementation), abi.encodeWithSelector(RoleRegistry.initialize.selector, owner));
        roleRegistryInstance = RoleRegistry(address(roleRegistryProxy));

        // Grant UPGRADE_TIMELOCK_ROLE to `owner` up-front so every later upgradeTo
        // pranked as `owner` (and the proxy-owner pranks below, which also resolve
        // to `owner` here) passes the new `onlyUpgradeTimelock` check on
        // `_authorizeUpgrade`. The rate limiter itself is constructed in Phase 2
        // below, after the eETH/weETH proxies are predeployed — its constructor
        // takes them as immutables.
        roleRegistryInstance.grantRole(roleRegistryInstance.UPGRADE_TIMELOCK_ROLE(), owner);

        blacklisterImplementation = new Blacklister(address(roleRegistryInstance));
        blacklisterInstance = Blacklister(address(new UUPSProxy(address(blacklisterImplementation), abi.encodeWithSelector(Blacklister.initialize.selector))));
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), owner);

        eigenLayerEigenPodManager = new MockEigenPodManager();
        eigenLayerDelegationManager = new MockDelegationManager();

        // Default to a stale-by-default mock so the chainlink branch in quoteByMarketValue
        // is a no-op for unit tests that don't explicitly exercise it. Fork paths set
        // stEthChainlinkFeed earlier to the live Chainlink aggregator.
        if (stEthChainlinkFeed == address(0)) {
            stEthChainlinkFeed = address(new MockChainlinkPriceFeed(int256(1 ether), 0));
        }

        // Liquifier's constructor now reverts on zero addresses for these. Unit tests
        // don't exercise the stETH/Lido paths, so dummy non-zero placeholders suffice.
        if (address(lidoWithdrawalQueue) == address(0)) lidoWithdrawalQueue = ILidoWithdrawalQueue(address(0xA2));
        if (address(stEth) == address(0)) stEth = ILido(address(0xA3));
        if (address(stEth_Eth_Pool) == address(0)) stEth_Eth_Pool = ICurvePool(address(0xA4));

        // =====================================================================
        // Phase 2: predeploy proxies pointing to a placeholder impl. After this
        // every proxy address is fixed, which breaks the cycles created by the
        // new immutable constructor args (e.g. LP <-> eETH, Admin <-> Oracle).
        // =====================================================================

        PlaceholderImpl placeholderImpl = new PlaceholderImpl();

        nodeOperatorManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        nodeOperatorManagerInstance = NodeOperatorManager(address(nodeOperatorManagerProxy));

        auctionManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        auctionInstance = AuctionManager(address(auctionManagerProxy));

        stakingManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        stakingManagerInstance = StakingManager(address(stakingManagerProxy));

        etherFiNodeManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        managerInstance = EtherFiNodesManager(payable(address(etherFiNodeManagerProxy)));

        liquidityPoolProxy = new UUPSProxy(address(placeholderImpl), "");
        liquidityPoolInstance = LiquidityPool(payable(address(liquidityPoolProxy)));

        liquifierProxy = new UUPSProxy(address(placeholderImpl), "");
        liquifierInstance = Liquifier(payable(liquifierProxy));

        eETHProxy = new UUPSProxy(address(placeholderImpl), "");
        eETHInstance = EETH(address(eETHProxy));

        weETHProxy = new UUPSProxy(address(placeholderImpl), "");
        weEthInstance = WeETH(address(weETHProxy));

        // EtherFiRateLimiter takes eETH/weETH as immutables now — it must be
        // constructed AFTER those proxies are predeployed but BEFORE any contract
        // that takes the rate limiter as a constructor immutable (eETH, weETH, LP,
        // EtherFiNodesManager, ...).
        rateLimiterImplementation = new EtherFiRateLimiter(address(roleRegistryInstance), address(eETHProxy), address(weETHProxy));
        rateLimiterProxy = new UUPSProxy(address(rateLimiterImplementation), "");
        rateLimiterInstance = EtherFiRateLimiter(address(rateLimiterProxy));
        rateLimiterInstance.initialize();

        membershipNftProxy = new UUPSProxy(address(placeholderImpl), "");
        membershipNftInstance = MembershipNFT(payable(membershipNftProxy));

        withdrawRequestNFTProxy = new UUPSProxy(address(placeholderImpl), "");
        withdrawRequestNFTInstance = WithdrawRequestNFT(payable(withdrawRequestNFTProxy));

        membershipManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        membershipManagerInstance = MembershipManagerV0(payable(membershipManagerProxy));

        UUPSProxy priorityQueueProxy = new UUPSProxy(address(placeholderImpl), "");
        priorityQueueInstance = PriorityWithdrawalQueue(payable(address(priorityQueueProxy)));

        etherFiAdminProxy = new UUPSProxy(address(placeholderImpl), "");
        etherFiAdminInstance = EtherFiAdmin(payable(etherFiAdminProxy));

        etherFiOracleProxy = new UUPSProxy(address(placeholderImpl), "");
        etherFiOracleInstance = EtherFiOracle(payable(etherFiOracleProxy));

        etherFiRestakerProxy = new UUPSProxy(address(placeholderImpl), "");
        etherFiRestakerInstance = EtherFiRestaker(payable(etherFiRestakerProxy));

        etherFiRedemptionManagerProxy = new UUPSProxy(address(placeholderImpl), "");
        etherFiRedemptionManagerInstance = EtherFiRedemptionManager(payable(etherFiRedemptionManagerProxy));

        // =====================================================================
        // Phase 3: deploy real impls and upgrade each proxy. Order matters where
        // a constructor *calls into* another contract. Liquifier must be live
        // before EtherFiRestaker is constructed, because EtherFiRestaker's
        // constructor reads liquifier.lido() / lidoWithdrawalQueue() / etc.
        // =====================================================================

        // Liquifier first — EtherFiRestaker's constructor reads from it.
        liquifierImplementation = new Liquifier(ILiquifier.ConstructorAddresses({
            liquidityPool: address(liquidityPoolProxy),
            lidoWithdrawalQueue: address(lidoWithdrawalQueue),
            lido: address(stEth),
            stEth_Eth_Pool: address(stEth_Eth_Pool),
            roleRegistry: address(roleRegistryInstance),
            stEthPriceFeed: stEthChainlinkFeed,
            blacklister: address(blacklisterInstance),
            etherfiRestaker: address(0xA5),
            l1SyncPool: address(0xA6)
        }), 100, LIQUIFIER_STALE_WINDOW, LIQUIFIER_MAX_PRICE_DEVIATION_BPS, STETH_MAX_PRICE_THRESHOLD);
        liquifierInstance.upgradeTo(address(liquifierImplementation));
        liquifierInstance.initialize(3600);

        // EtherFiNode (non-proxy beacon impl used by StakingManager)
        node = new EtherFiNode(
            address(liquidityPoolProxy),
            address(etherFiNodeManagerProxy),
            address(eigenLayerEigenPodManager),
            address(eigenLayerDelegationManager)
        );

        // NodeOperatorManager
        nodeOperatorManagerImplementation = new NodeOperatorManager(address(roleRegistryInstance), address(auctionManagerProxy));
        nodeOperatorManagerInstance.upgradeTo(address(nodeOperatorManagerImplementation));
        nodeOperatorManagerInstance.initialize();

        // AuctionManager
        auctionImplementation = new AuctionManager(
            address(roleRegistryInstance),
            address(blacklisterInstance),
            address(nodeOperatorManagerProxy),
            address(stakingManagerProxy),
            address(treasuryInstance)
        );
        auctionInstance.upgradeTo(address(auctionImplementation));
        auctionInstance.initialize();

        // StakingManager
        stakingManagerImplementation = new StakingManager(
            address(liquidityPoolProxy),
            address(etherFiNodeManagerProxy),
            address(depositContractEth2),
            address(auctionManagerProxy),
            address(node),
            address(roleRegistryInstance)
        );
        stakingManagerInstance.upgradeTo(address(stakingManagerImplementation));

        // EtherFiNodesManager
        managerImplementation = new EtherFiNodesManager(
            address(stakingManagerProxy),
            address(roleRegistryInstance),
            address(rateLimiterInstance)
        );
        managerInstance.upgradeTo(address(managerImplementation));

        // TNFT — fresh proxy, no circular deps
        TNFTImplementation = new TNFT();
        TNFTProxy = new UUPSProxy(address(TNFTImplementation), "");
        TNFTInstance = TNFT(address(TNFTProxy));
        TNFTInstance.initialize(address(stakingManagerInstance));
        TNFTInstance.initializeOnUpgrade(address(managerInstance));

        // BNFT — fresh proxy; constructor immutables wired to predeployed proxies
        BNFTImplementation = new BNFT();
        BNFTProxy = new UUPSProxy(address(BNFTImplementation), "");
        BNFTInstance = BNFT(address(BNFTProxy));
        BNFTInstance.initialize(address(stakingManagerInstance));

        // ProtocolRevenueManager (archive — no circular deps)
        protocolRevenueManagerImplementation = new ProtocolRevenueManager();
        protocolRevenueManagerProxy = new UUPSProxy(address(protocolRevenueManagerImplementation), "");
        protocolRevenueManagerInstance = ProtocolRevenueManager(payable(address(protocolRevenueManagerProxy)));
        protocolRevenueManagerInstance.initialize();
        protocolRevenueManagerInstance.updateAdmin(alice);

        // RegulationsManager (archive — no circular deps)
        regulationsManagerImplementation = new RegulationsManager();
        vm.expectRevert("Initializable: contract is already initialized");
        regulationsManagerImplementation.initialize();
        regulationsManagerProxy = new UUPSProxy(address(regulationsManagerImplementation), "");
        regulationsManagerInstance = RegulationsManager(address(regulationsManagerProxy));
        regulationsManagerInstance.initialize();
        regulationsManagerInstance.updateAdmin(alice, true);

        // Test tokens, address provider
        rETH = new TestERC20("Rocket Pool ETH", "rETH");
        rETH.mint(alice, 10e18);
        rETH.mint(bob, 10e18);
        cbEthTestERC = new TestERC20("Staked ETH", "wstETH");
        cbEthTestERC.mint(alice, 10e18);
        cbEthTestERC.mint(bob, 10e18);
        wstETH = new TestERC20("Coinbase ETH", "cbEthTestERC");
        wstETH.mint(alice, 10e18);
        wstETH.mint(bob, 10e18);
        sfrxEth = new TestERC20("Frax ETH", "sfrxEth");
        sfrxEth.mint(alice, 10e18);
        sfrxEth.mint(bob, 10e18);
        addressProviderInstance = new AddressProvider(address(owner));

        liquidityPoolImplementation = new LiquidityPool(
            ILiquidityPool.ConstructorAddresses({
                stakingManager: address(0x0),
                nodesManager: address(0x0),
                eETH: address(0x0),
                withdrawRequestNFT: address(0x0),
                liquifier: address(0x0),
                etherFiRedemptionManager: address(0x0),
                roleRegistry: address(0x0),
                priorityWithdrawalQueue: address(0x0),
                blacklister: address(0x0),
                etherFiAdminContract: address(0x0)
            })
        );

        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), admin);

        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), chad);
        // ETHERFI_REDEMPTION_MANAGER_ADMIN_ROLE consolidated into OPERATION_TIMELOCK_ROLE


        // Default to a stale-by-default mock so the chainlink branch in quoteByMarketValue
        // is a no-op for unit tests that don't explicitly exercise it. Fork paths set
        // stEthChainlinkFeed earlier to the live Chainlink aggregator.
        if (stEthChainlinkFeed == address(0)) {
            stEthChainlinkFeed = address(new MockChainlinkPriceFeed(int256(1 ether), 0));
        }

        // Re-deploy the impl now that etherFiRestakerProxy is known and upgrade the
        // already-initialized proxy in place. Creating a fresh proxy here would drop
        // the initialized owner set in Phase 3 and break later upgradeTo calls.
        liquifierImplementation = new Liquifier(ILiquifier.ConstructorAddresses({
            liquidityPool: address(liquidityPoolProxy),
            lidoWithdrawalQueue: address(lidoWithdrawalQueue),
            lido: address(stEth),
            stEth_Eth_Pool: address(stEth_Eth_Pool),
            roleRegistry: address(roleRegistryInstance),
            stEthPriceFeed: stEthChainlinkFeed,
            blacklister: address(blacklisterInstance),
            etherfiRestaker: address(etherFiRestakerProxy),
            l1SyncPool: address(0xA6)
        }), 100, LIQUIFIER_STALE_WINDOW, LIQUIFIER_MAX_PRICE_DEVIATION_BPS, STETH_MAX_PRICE_THRESHOLD);
        liquifierInstance.upgradeTo(address(liquifierImplementation));

        // TODO - not sure what `name` and `versiona` are for
        eETHImplementation = new EETH(address(liquidityPoolProxy), address(roleRegistryInstance), address(blacklisterInstance), address(rateLimiterInstance));
        vm.expectRevert("Initializable: contract is already initialized");
        eETHImplementation.initialize();
        eETHInstance.upgradeTo(address(eETHImplementation));
        eETHInstance.initialize();

        // WeETH
        weEthImplementation = new WeETH(address(eETHProxy), address(liquidityPoolProxy), address(roleRegistryInstance), address(blacklisterInstance));
        vm.expectRevert("Initializable: contract is already initialized");
        weEthImplementation.initialize();
        weEthInstance.upgradeTo(address(weEthImplementation));
        weEthInstance.initialize();

        // EETH/WEETH operating admin consolidated into OPERATION_MULTISIG_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), admin);

        // Per-address rate-limit buckets are opt-in (Guardian creates them on demand).
        // The global MINT/BURN buckets ARE required — eETH/weETH call consumeToken
        // on every supply change and that reverts UnknownLimit if the bucket is missing.
        // Bootstrap at unbounded capacity here so generic tests aren't rate-limited;
        // rate-limit-specific tests override capacity/refill via the admin path.
        _setupGlobalMintBurnBuckets();

        vm.stopPrank();
        vm.prank(alice);
        regulationsManagerInstance.initializeNewWhitelist(termsAndConditionsHash);
        vm.startPrank(owner);

        // MembershipNFT
        membershipNftImplementation = new MembershipNFT(
            address(liquidityPoolProxy),
            address(membershipManagerProxy),
            address(roleRegistryInstance),
            address(blacklisterInstance)
        );
        membershipNftInstance.upgradeTo(address(membershipNftImplementation));

        // WithdrawRequestNFT
        withdrawRequestNFTImplementation = new WithdrawRequestNFT(
            address(liquidityPoolProxy),
            address(roleRegistryInstance),
            address(blacklisterInstance),
            address(etherFiAdminProxy)
        );
        withdrawRequestNFTInstance.upgradeTo(address(withdrawRequestNFTImplementation));

        // MembershipManager (V0). Tests later upgrade to V1 via _upgradeMembershipManagerFromV0ToV1.
        membershipManagerImplementation = new MembershipManagerV0();
        membershipManagerInstance.upgradeTo(address(membershipManagerImplementation));

        // PriorityWithdrawalQueue — upgrade + initialize in one call
        priorityQueueImplementation = new PriorityWithdrawalQueue(
            address(liquidityPoolProxy),
            address(eETHProxy),
            address(weETHProxy),
            address(blacklisterInstance),
            address(roleRegistryInstance),
            1 hours
        );
        priorityQueueInstance.upgradeToAndCall(
            address(priorityQueueImplementation),
            abi.encodeWithSelector(PriorityWithdrawalQueue.initialize.selector)
        );

        // EtherFiAdmin
        etherFiAdminImplementation = new EtherFiAdmin(
            IEtherFiAdmin.ConstructorAddresses({
                etherFiOracle: address(etherFiOracleProxy),
                stakingManager: address(stakingManagerProxy),
                auctionManager: address(auctionManagerProxy),
                etherFiNodesManager: address(etherFiNodeManagerProxy),
                liquidityPool: address(liquidityPoolProxy),
                withdrawRequestNft: address(withdrawRequestNFTProxy),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueProxy)
            }),
            10_000, 1_000, 7200, 100_000 ether, 1000
        );
        etherFiAdminInstance.upgradeTo(address(etherFiAdminImplementation));

        // CumulativeMerkleRewardsDistributor (no circular deps)
        cumulativeMerkleRewardsDistributorImplementation = new CumulativeMerkleRewardsDistributor(address(roleRegistryInstance));
        cumulativeMerkleRewardsDistributorProxy = new UUPSProxy(address(cumulativeMerkleRewardsDistributorImplementation), "");
        cumulativeMerkleRewardsDistributorInstance = CumulativeMerkleRewardsDistributor(payable(address(cumulativeMerkleRewardsDistributorProxy)));
        cumulativeMerkleRewardsDistributorInstance.initialize();

        // CumulativeMerkleRewardsDistributor admin/claim-delay-setter consolidated into EXECUTOR_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), admin);

        // EtherFiOracle
        etherFiOracleImplementation = new EtherFiOracle(1, address(etherFiAdminProxy), address(roleRegistryInstance));
        etherFiOracleInstance.upgradeTo(address(etherFiOracleImplementation));

        // EtherFiRestaker — constructor reads from liquifier, which is initialized above
        etherFiRestakerImplementation = new EtherFiRestaker(
            address(liquidityPoolProxy),
            address(liquifierProxy),
            address(0x0),
            address(etherFiRedemptionManagerProxy),
            address(roleRegistryInstance),
            address(rateLimiterInstance),
            address(eigenLayerStrategyManager),
            address(eigenLayerDelegationManager)
        );
        etherFiRestakerInstance.upgradeTo(address(etherFiRestakerImplementation));

        // EtherFiRedemptionManager
        EtherFiRedemptionManager etherFiRedemptionManagerImpl = new EtherFiRedemptionManager(
            IEtherFiRedemptionManager.ConstructorAddresses({
                liquidityPool: address(liquidityPoolProxy),
                eEth: address(eETHProxy),
                weEth: address(weETHProxy),
                treasury: address(treasuryInstance),
                roleRegistry: address(roleRegistryInstance),
                etherFiRestaker: address(etherFiRestakerProxy),
                priorityWithdrawalQueue: address(priorityQueueProxy),
                blacklister: address(blacklisterInstance),
                stEthPriceFeed: stEthChainlinkFeed
            }),
            10_000, 100, 10_000,
            LIQUIFIER_STALE_WINDOW,
            STETH_MAX_PRICE_THRESHOLD
        );
        etherFiRedemptionManagerInstance.upgradeTo(address(etherFiRedemptionManagerImpl));
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), owner);

        // LiquidityPool — every dep is now a known proxy address
        liquidityPoolImplementation = new LiquidityPool(
            ILiquidityPool.ConstructorAddresses({
                stakingManager: address(stakingManagerProxy),
                nodesManager: address(etherFiNodeManagerProxy),
                eETH: address(eETHProxy),
                withdrawRequestNFT: address(withdrawRequestNFTProxy),
                liquifier: address(liquifierProxy),
                etherFiRedemptionManager: address(etherFiRedemptionManagerProxy),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueProxy),
                blacklister: address(blacklisterInstance),
                etherFiAdminContract: address(etherFiAdminProxy)
            })
        );
        liquidityPoolInstance.upgradeTo(address(liquidityPoolImplementation));

        // =====================================================================
        // Phase 4: initialize proxies and wire up roles. These `initialize` /
        // `initializeOnUpgrade` calls now only write `DEPRECATED_*` storage;
        // live behavior comes from immutables. Calls that used to set
        // now-immutable fields are intentionally skipped:
        //   - LP.initializeOnUpgrade, LP.initializeVTwoDotFourNine
        //   - EtherFiAdmin.initializeRoleRegistry
        //   - EtherFiOracle.setEtherFiAdmin (removed)
        //   - NodeOperatorManager.setAuctionContractAddress (removed)
        //   - AuctionManager.setStakingManagerContractAddress (removed)
        // =====================================================================
        liquidityPoolInstance.initialize();
        // Bootstrap escrow migration flag (no `must be zero` check on immutables).
        liquidityPoolInstance.initializeOnUpgradeV2();

        membershipNftInstance.initialize("https://etherfi-cdn/{id}.json", address(membershipManagerInstance));

        withdrawRequestNFTInstance.initialize();
        // Push the share-rate-freeze sentinel checkpoint that the new finalizeRequests
        // guard requires. We're inside an active `vm.startPrank(owner)` block here and
        // `owner` was granted UPGRADE_TIMELOCK_ROLE in Phase 1, so no extra prank needed.
        withdrawRequestNFTInstance.initializeShareRateFreezeUpgrade();

        membershipManagerInstance.initialize(
            address(eETHInstance),
            address(liquidityPoolInstance),
            address(membershipNftInstance),
            address(treasuryInstance),
            address(protocolRevenueManagerInstance)
        );

        membershipManagerInstance.updateAdmin(alice, true);

        // special case for forked tests utilizing oracle
        // can't use env variable because then it would apply to all tests including non-forked ones
        if (block.chainid == 1) {
            genesisSlotTimestamp = 1606824023;
        } else if (block.chainid == 5) {
            // goerli
            genesisSlotTimestamp = uint32(1616508000);
        } else if (block.chainid == 17000) {
            // holesky
            genesisSlotTimestamp = 1695902400;
            beaconChainOracle = IBeaconChainOracle(0x4C116BB629bff7A8373c2378bBd919f8349B8f25);
        } else {
            genesisSlotTimestamp = 0;
        }
        // Initialize quorum at 1 so we can add committee members one-by-one
        // without tripping the _checkQuorum invariant. Each add bumps quorum
        // alongside numActive so the (members, quorum) pair stays in the
        // valid band (quorum >= minQuorum, numActive >= quorum,
        // numActive < 2 * quorum).
        etherFiOracleInstance.initialize(1, 1024, 0, 32, 12, genesisSlotTimestamp);
        etherFiOracleInstance.addCommitteeMember(alice, 1);
        etherFiOracleInstance.addCommitteeMember(bob, 2);

        vm.stopPrank();

        vm.startPrank(alice);
        membershipManagerInstance.setTopUpCooltimePeriod(28 days);
        vm.stopPrank();

        vm.startPrank(owner);

        tvlOracle = new TVLOracle(alice);

        etherFiAdminInstance.initialize(
            10000,
            0
        );
        uint256 BLOCKS_IN_DAY = 7200;
        address[] memory tokens = new address[](2);
        tokens[0] = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE); //eth
        tokens[1] = address(eETHInstance);
        uint256[] memory lastProcessedAtBlocks = new uint256[](2);
        lastProcessedAtBlocks[0] = lastProcessedAtBlocks[1] = 0;

        vm.startPrank(owner);
     
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), address(etherFiAdminInstance));
        roleRegistryInstance.grantRole(roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE(), address(etherFiAdminInstance));
        // ETHERFI_ORACLE_EXECUTOR_ADMIN_ROLE consolidated into OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), alice);
        // ETHERFI_ORACLE_EXECUTOR_TASK_MANAGER_ROLE consolidated into ORACLE_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.ORACLE_OPERATIONS_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), address(etherFiAdminInstance));

        // WITHDRAW_REQUEST_NFT_ADMIN_ROLE consolidated into OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), address(alice));
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), address(etherFiAdminInstance));
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), address(admin));

        // INVALIDATE_WITHDRAW_REQUEST_ROLE consolidated into GUARDIAN_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), address(alice));
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), address(etherFiAdminInstance));
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), address(admin));
        // pause() is gated by SUPER_GUARDIAN; alice pauses WithdrawRequestNFT just below.
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), address(alice));

        vm.stopPrank();
        vm.startPrank(alice);
        etherFiAdminInstance.setValidatorTaskBatchSize(100);
        liquidityPoolInstance.setMaxWithdrawAmount(1000 ether);
        liquidityPoolInstance.setMinWithdrawAmount(0.001 ether);
        // PR #385: the new per-rebase caps (positive in LP, negative in EtherFiAdmin)
        // would reject the large artificial rebases many generic tests perform on a small
        // fresh-deploy TVL. Disable them here (100% = effectively no bound); dedicated
        // tests set explicit values to exercise enforcement.
        etherFiAdminInstance.setMaxNegativeRebaseBps(10_000);
        // Pause WithdrawRequestNFT so existing tests that unPauseContract in their
        // own setUp continue to find it paused (initializeOnUpgrade used to set this).
        withdrawRequestNFTInstance.pause();
        vm.stopPrank();

        vm.startPrank(owner);
        // configure eigenlayer dependency differently for mainnet vs testnet because we rely
        // on the contracts already deployed by eigenlayer on those chains
        bool restakingBnftDeposits;
        if (block.chainid == 1) {
            restakingBnftDeposits = true;
            eigenLayerStrategyManager = IEigenLayerStrategyManager(0x858646372CC42E1A627fcE94aa7A7033e7CF075A);
            eigenLayerEigenPodManager = IEigenPodManager(0x91E677b07F7AF907ec9a428aafA9fc14a0d3A338);
            eigenLayerDelegationManager = IDelegationManager(0x39053D51B77DC0d36036Fc1fCc8Cb819df8Ef37A);
            eigenLayerTimelock = ITimelock(0xA6Db1A8C5a981d1536266D2a393c5F8dDb210EAF);
        } else if (block.chainid == 17000) {
            restakingBnftDeposits = false;
            eigenLayerEigenPodManager = IEigenPodManager(0x30770d7E3e71112d7A6b7259542D1f680a70e315);
        } else {
            restakingBnftDeposits = false;
        }

        _initOracleReportsforTesting();
        // NODE_OPERATOR_MANAGER_ADMIN_ROLE consolidated into OPERATION_MULTISIG_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), alice);
        // unpause()/unpauseUntil() are gated by SUPER_GUARDIAN; mirror the addresses tests unpause as.
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), alice);
        vm.stopPrank();

        // LiquidityPool no longer starts paused at deploy (pause state moved to the namespaced
        // Pausable storage), so only unpause if it is actually paused.
        if (liquidityPoolInstance.paused()) {
            vm.startPrank(alice);
            liquidityPoolInstance.unpause();
            vm.stopPrank();
        }

        vm.startPrank(owner);
        _approveNodeOperators();
        _setUpNodeOperatorWhitelist();

        protocolRevenueManagerInstance.setAuctionManagerAddress(address(auctionInstance));
        protocolRevenueManagerInstance.setEtherFiNodesManagerAddress(address(managerInstance));

        vm.stopPrank();

        _initializeMembershipTiers();
        _initializePeople();
        _initializeEtherFiAdmin();
    }

    function _upgrade_contracts() internal {
        _upgrade_liquidity_pool_contract();
        _upgrade_etherfiAdmin();
    }

    function _upgrade_weETH() internal {
        address newWeETHImpl = address(new WeETH(address(eETHInstance), address(liquidityPoolInstance), address(roleRegistryInstance), address(blacklisterInstance)));
        vm.prank(owner);
        weEthInstance.upgradeTo(newWeETHImpl);
        // eETH calls consumeToken(EETH_{MINT,BURN}_LIMIT_ID, ...) on every mint/burn;
        // bootstrap those at unbounded capacity for fork tests. (weETH is no longer
        // rate-limited.) Caller has no active prank here, so prank as `owner`
        // (granted OPERATION_TIMELOCK_ROLE upstream).
        vm.startPrank(owner);
        _setupGlobalMintBurnBuckets();
        vm.stopPrank();
    }

    /// @dev Idempotently creates the 2 global eETH MINT/BURN buckets at unbounded
    ///      capacity and whitelists eETH as consumer of each ID. IDs are computed via
    ///      keccak256 directly so this works even on the realistic-fork path where eETH
    ///      isn't upgraded yet (calling `eETHInstance.EETH_MINT_LIMIT_ID()` on the
    ///      deployed impl would revert with "unrecognized selector").
    ///      Caller must already be pranked as a holder of OPERATION_TIMELOCK_ROLE.
    function _setupGlobalMintBurnBuckets() internal {
        uint64 maxUint64 = type(uint64).max;
        bytes32 eethMintId   = keccak256("EETH_MINT_LIMIT_ID");
        bytes32 eethBurnId   = keccak256("EETH_BURN_LIMIT_ID");

        bytes32[2] memory eethIds  = [eethMintId,  eethBurnId];

        for (uint256 i = 0; i < eethIds.length; i++) {
            if (!rateLimiterInstance.limitExists(eethIds[i])) {
                rateLimiterInstance.createNewLimiter(eethIds[i], maxUint64, maxUint64);
            } else {
                rateLimiterInstance.setCapacity(eethIds[i], maxUint64);
                rateLimiterInstance.setRefillRate(eethIds[i], maxUint64);
                rateLimiterInstance.setRemaining(eethIds[i], maxUint64);
            }
            rateLimiterInstance.updateConsumers(eethIds[i], address(eETHInstance), true);
        }
    }

    function _upgrade_etherfiAdmin() internal {
        address newAdminImpl = address(new EtherFiAdmin(
            IEtherFiAdmin.ConstructorAddresses({
                etherFiOracle: address(etherFiOracleInstance),
                stakingManager: address(stakingManagerInstance),
                auctionManager: address(auctionInstance),
                etherFiNodesManager: address(managerInstance),
                liquidityPool: address(liquidityPoolInstance),
                withdrawRequestNft: address(withdrawRequestNFTInstance),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance)
            }),
            10_000, 1_000, 7200
        , 100_000 ether, 1000));
        vm.prank(roleRegistryInstance.owner());
        etherFiAdminInstance.upgradeTo(newAdminImpl);
    }

    function _upgradeOracleAndAdminForFork() internal {
        address newOracleImpl = address(new EtherFiOracle(1, address(etherFiAdminInstance), address(roleRegistryInstance)));
        vm.prank(roleRegistryInstance.owner());
        etherFiOracleInstance.upgradeTo(newOracleImpl);

        address newAdminImpl = address(new EtherFiAdmin(
            IEtherFiAdmin.ConstructorAddresses({
                etherFiOracle: address(etherFiOracleInstance),
                stakingManager: address(stakingManagerInstance),
                auctionManager: address(auctionInstance),
                etherFiNodesManager: address(managerInstance),
                liquidityPool: address(liquidityPoolInstance),
                withdrawRequestNft: address(withdrawRequestNFTInstance),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance)
            }),
            10_000, 1_000, 7200
        , 100_000 ether, 1000));
        vm.prank(roleRegistryInstance.owner());
        etherFiAdminInstance.upgradeTo(newAdminImpl);
    }

    function setupRoleRegistry() public {
        // TODO: I don't love the coupling here but it was too easy to make tests
        // where the roleRegistry global var diverged from the one set in the manager instance.
        // We should work toward a better system that for each contract, will deploy+initialize
        // proxy if it doesn't exist, or upgrade to the latest version otherwise
        _upgrade_contracts();

        if (address(liquidityPoolInstance.roleRegistry()) == address(0x0)) {
            // deploy new versions of role registry
            roleRegistryImplementation = new RoleRegistry(address(0xdead));
            bytes memory initializerData =  abi.encodeWithSelector(RoleRegistry.initialize.selector, admin);
            roleRegistryInstance = RoleRegistry(address(new UUPSProxy(address(roleRegistryImplementation), initializerData)));
            superAdmin = admin;


            // upgrade our existing contracts to utilize `roleRegistry`
            vm.stopPrank();
            vm.startPrank(owner);
            PriorityWithdrawalQueue priorityQueueImplementation = new PriorityWithdrawalQueue(address(liquidityPoolInstance), address(eETHInstance), address(weEthInstance), address(blacklisterInstance), address(roleRegistryInstance), 1 hours);
            UUPSProxy priorityQueueProxy = new UUPSProxy(
                address(priorityQueueImplementation),
                abi.encodeWithSelector(PriorityWithdrawalQueue.initialize.selector)
            );
            priorityQueueInstance = PriorityWithdrawalQueue(payable(address(priorityQueueProxy)));
            EtherFiRedemptionManager etherFiRedemptionManagerImplementation = new EtherFiRedemptionManager(
                IEtherFiRedemptionManager.ConstructorAddresses({
                    liquidityPool: address(liquidityPoolInstance),
                    eEth: address(eETHInstance),
                    weEth: address(weEthInstance),
                    treasury: address(treasuryInstance),
                    roleRegistry: address(roleRegistryInstance),
                    etherFiRestaker: address(etherFiRestakerInstance),
                    priorityWithdrawalQueue: address(priorityQueueInstance),
                    blacklister: address(blacklisterInstance),
                    stEthPriceFeed: stEthChainlinkFeed
                }),
                10_000, 100, 10_000,
                LIQUIFIER_STALE_WINDOW,
                STETH_MAX_PRICE_THRESHOLD
            );
            etherFiRedemptionManagerProxy = new UUPSProxy(address(etherFiRedemptionManagerImplementation), "");
            etherFiRedemptionManagerInstance = EtherFiRedemptionManager(payable(etherFiRedemptionManagerProxy));
            etherFiRedemptionManagerInstance.initialize();
        }

        vm.startPrank(admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_MULTISIG_ROLE(), address(etherFiAdminInstance));
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), admin);
        roleRegistryInstance.grantRole(roleRegistryInstance.GUARDIAN_ROLE(), address(etherFiAdminInstance));
        roleRegistryInstance.grantRole(roleRegistryInstance.SUPER_GUARDIAN_ROLE(), admin);

        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), owner);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), chad);
        // ETHERFI_ORACLE_EXECUTOR_ADMIN_ROLE -> OPERATION_TIMELOCK_ROLE (already granted above)
        // ETHERFI_ORACLE_EXECUTOR_TASK_MANAGER_ROLE -> ORACLE_OPERATIONS_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.ORACLE_OPERATIONS_ROLE(), alice);
        vm.startPrank(alice);
        etherFiAdminInstance.setValidatorTaskBatchSize(100);
        vm.stopPrank();
    }

    function _initOracleReportsforTesting() internal {
        uint256[] memory validatorsToApprove = new uint256[](0);
        uint256[] memory validatorsToExit = new uint256[](0);
        uint256[] memory exitedValidators = new uint256[](0);
        uint32[] memory  exitTimestamps = new uint32[](0);
        reportAtPeriod2A = IEtherFiOracle.OracleReport(1, 0, 1024 - 1, 0, 1024 - 1, 1, 0,validatorsToApprove, 0, 0, new uint256[](0));
        reportAtPeriod2B = IEtherFiOracle.OracleReport(1, 0, 1024 - 1, 0, 1024 - 1, 1, 0,validatorsToApprove, 1, 0, new uint256[](0));
        reportAtPeriod2C = IEtherFiOracle.OracleReport(2, 0, 1024 - 1, 0, 1024 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtPeriod3 = IEtherFiOracle.OracleReport(1, 0, 2048 - 1, 0, 2048 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtPeriod3A = IEtherFiOracle.OracleReport(1, 0, 2048 - 1, 0, 3 * 1024 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtPeriod3B = IEtherFiOracle.OracleReport(1, 0, 2048 - 1, 1, 2 * 1024 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtPeriod4 = IEtherFiOracle.OracleReport(1, 2 * 1024, 1024 * 3 - 1, 2 * 1024, 3 * 1024 - 1, 0, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtSlot3071 = IEtherFiOracle.OracleReport(1, 2048, 3072 - 1, 2048, 3072 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
        reportAtSlot4287 = IEtherFiOracle.OracleReport(1, 3264, 4288 - 1, 3264, 4288 - 1, 1, 0, validatorsToApprove, 1, 0, new uint256[](0));
    }

    function _merkleSetup() internal {
    }


    function _initializeMembershipTiers() internal {
        uint40 requiredPointsForTier = 0;
        vm.startPrank(alice);
        for (uint256 i = 0; i < 5; i++) {
            requiredPointsForTier += uint40(28 * 24 * i);
            uint24 weight = uint24(i + 1);
            membershipManagerInstance.addNewTier(requiredPointsForTier, weight);
        }
        vm.stopPrank();
    }

    function _initializePeople() internal {
        for (uint256 i = 1000; i < 1000 + 36; i++) {
            address actor = vm.addr(i);
            actors.push(actor);
            whitelistIndices.push(whiteListedAddresses.length);
            whiteListedAddresses.push(keccak256(abi.encodePacked(actor)));
        }
    }

    function _setUpNodeOperatorWhitelist() internal {
        nodeOperatorManagerInstance.addToWhitelist(0xCd5EBC2dD4Cb3dc52ac66CEEcc72c838B40A5931);
        nodeOperatorManagerInstance.addToWhitelist(0x9154a74AAfF2F586FB0a884AeAb7A64521c64bCf);
        nodeOperatorManagerInstance.addToWhitelist(0xCDca97f61d8EE53878cf602FF6BC2f260f10240B);
        nodeOperatorManagerInstance.addToWhitelist(alice);
        nodeOperatorManagerInstance.addToWhitelist(bob);
        nodeOperatorManagerInstance.addToWhitelist(chad);
        nodeOperatorManagerInstance.addToWhitelist(dan);
        nodeOperatorManagerInstance.addToWhitelist(elvis);
        nodeOperatorManagerInstance.addToWhitelist(greg);
        nodeOperatorManagerInstance.addToWhitelist(address(liquidityPoolInstance));
        nodeOperatorManagerInstance.addToWhitelist(owner);
        nodeOperatorManagerInstance.addToWhitelist(henry);
    }

    function _merkleSetupMigration() internal {
    }

    function _perform_eigenlayer_upgrade() public {
        vm.warp(block.timestamp + 12 days);

        vm.prank(eigenLayerTimelock.admin());
        eigenLayerTimelock.executeTransaction(
            0x369e6F597e22EaB55fFb173C6d9cD234BD699111,
            0,
            "",
            hex"6a76120200000000000000000000000040a2accbd92bca938b02010e17a5b8929b49130d0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000014000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000007a000000000000000000000000000000000000000000000000000000000000006248d80ff0a000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000005d3008b9566ada63b64d1e1dcf1418b43fd1433b724440000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004499a88ec400000000000000000000000039053d51b77dc0d36036fc1fcc8cb819df8ef37a0000000000000000000000001784be6401339fc0fedf7e9379409f5c1bfe9dda008b9566ada63b64d1e1dcf1418b43fd1433b724440000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004499a88ec4000000000000000000000000d92145c07f8ed1d392c1b88017934e301cc1c3cd000000000000000000000000f3234220163a757edf1e11a8a085638d9b236614008b9566ada63b64d1e1dcf1418b43fd1433b724440000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004499a88ec4000000000000000000000000858646372cc42e1a627fce94aa7a7033e7cf075a00000000000000000000000070f44c13944d49a236e3cd7a94f48f5dab6c619b008b9566ada63b64d1e1dcf1418b43fd1433b724440000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004499a88ec40000000000000000000000007fe7e9cc0f274d2435ad5d56d5fa73e47f6a23d80000000000000000000000004bb6731b02314d40abbffbc4540f508874014226008b9566ada63b64d1e1dcf1418b43fd1433b724440000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004499a88ec400000000000000000000000091e677b07f7af907ec9a428aafa9fc14a0d3a338000000000000000000000000e4297e3dadbc7d99e26a2954820f514cb50c5762005a2a4f2f3c18f09179b6703e63d9edd165909073000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000243659cfe60000000000000000000000008ba40da60f0827d027f029acee62609f0527a2550039053d51b77dc0d36036fc1fcc8cb819df8ef37a00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000024635bbd10000000000000000000000000000000000000000000000000000000000000c4e00091e677b07f7af907ec9a428aafa9fc14a0d3a33800000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000024c1de3aef000000000000000000000000343907185b71adf0eba9567538314396aa9854420091e677b07f7af907ec9a428aafa9fc14a0d3a33800000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000024463db0380000000000000000000000000000000000000000000000000000000065f1b0570039053d51b77dc0d36036fc1fcc8cb819df8ef37a00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000024fabc1cbc00000000000000000000000000000000000000000000000000000000000000000091e677b07f7af907ec9a428aafa9fc14a0d3a33800000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000024fabc1cbc000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000041000000000000000000000000a6db1a8c5a981d1536266d2a393c5f8ddb210eaf00000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000",
            1712559600
        );
    }

    function _perform_etherfi_upgrade() public {
        vm.warp(block.timestamp + 4 days);

        vm.startPrank(0xcdd57D11476c22d265722F68390b036f3DA48c21);

        // Liquifier, initialize, register dummy

        address[] memory targets = new address[](4);
        targets[0] = 0x9FFDF407cDe9a93c47611799DA23924Af3EF764F;
        targets[1] = 0x9FFDF407cDe9a93c47611799DA23924Af3EF764F;
        targets[2] = 0x9FFDF407cDe9a93c47611799DA23924Af3EF764F;
        targets[3] = 0x9FFDF407cDe9a93c47611799DA23924Af3EF764F;
        // targets[4] = 0x9FFDF407cDe9a93c47611799DA23924Af3EF764F;

        bytes[] memory payloads = new bytes[](4);
        payloads[0] = hex"3659CFE600000000000000000000000061E2CA79CA3D90FD1440976A6C9641431B3F296A";
        payloads[1] = hex"B218FF8F000000000000000000000000D789870BEA40D056A4D26055D0BEFCC8755DA146";
        payloads[2] = hex"F3820F2700000000000000000000000083998E169026136760BE6AF93E776C2F352D4B28000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000001";
        payloads[3] = hex"F3820F270000000000000000000000000295E0CE709723FB25A28B8F67C54A488BA5AE46000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000001";
        // LINEA // payloads[3] = hex"F3820F2700000000000000000000000061FF310AC15A517A846DA08AC9F9ABF2A0F9A2BF000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000001";

        uint256[] memory values = new uint256[](4);
        values[0] = 0;
        values[1] = 0;
        values[2] = 0;
        values[3] = 0;
        // values[4] = 0;

        for (uint256 i = 0; i < targets.length; i++) {
            etherFiTimelockInstance.execute(
                targets[i],
                values[i],
                payloads[i],
                0x0,
                0x0
            );
        }
        vm.stopPrank();
    }

    function _upgradeMembershipManagerFromV0ToV1() internal {
        assertEq(membershipManagerInstance.getImplementation(), address(membershipManagerImplementation));
        membershipManagerV1Implementation = new MembershipManager(
            address(eETHInstance),
            address(liquidityPoolInstance),
            address(membershipNftInstance),
            address(roleRegistryInstance),
            address(blacklisterInstance)
        );
        vm.startPrank(owner);
        membershipManagerInstance.upgradeTo(address(membershipManagerV1Implementation));
        membershipManagerV1Instance = MembershipManager(payable(membershipManagerProxy));
        assertEq(membershipManagerV1Instance.getImplementation(), address(membershipManagerV1Implementation));
        vm.stopPrank();
    }

    function _getDepositRoot() internal view returns (bytes32) {
        bytes32 onchainDepositRoot = depositContractEth2.get_deposit_root();
        return onchainDepositRoot;
    }

    function _transferTo(address _recipient, uint256 _amount) internal {
        vm.deal(owner, address(owner).balance + _amount);
        vm.prank(owner);
        (bool sent,) = payable(_recipient).call{value: _amount}("");
        assertEq(sent, true);
    }

    // effect: current slot x, moveClock y slots, you are at x + y
    function _moveClock(int256 numSlots) internal {
        assertEq(numSlots >= 0, true);
        vm.roll(block.number + uint256(numSlots));
        vm.warp(genesisSlotTimestamp + 12 * block.number);
    }

    function _initializeEtherFiAdmin() internal {
        vm.startPrank(owner);

        // ETHERFI_ORACLE_ADMIN_ROLE -> OPERATION_TIMELOCK_ROLE
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), alice);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), owner);

        address admin = address(etherFiAdminInstance);
        //stakingManagerInstance.updateAdmin(admin, true);
        // liquidityPoolInstance.updateAdmin(admin, true);
        membershipManagerInstance.updateAdmin(admin, true);
        roleRegistryInstance.grantRole(roleRegistryInstance.OPERATION_TIMELOCK_ROLE(), admin);

        vm.stopPrank();
    }

    function _approveNodeOperators() internal {
        address[] memory users = new address[](4);
        users[0] = address(alice);
        users[1] = address(bob);
        users[2] = address(bob);
        users[3] = address(owner);

        ILiquidityPool.SourceOfFunds[] memory approvedTags = new ILiquidityPool.SourceOfFunds[](4);
        approvedTags[0] = ILiquidityPool.SourceOfFunds.EETH;
        approvedTags[1] = ILiquidityPool.SourceOfFunds.ETHER_FAN;
        approvedTags[2] = ILiquidityPool.SourceOfFunds.EETH;
        approvedTags[3] = ILiquidityPool.SourceOfFunds.EETH;

        bool[] memory approvals = new bool[](4);
        approvals[0] = true;
        approvals[1] = true;
        approvals[2] = true;
        approvals[3] = true;

        nodeOperatorManagerInstance.batchUpdateOperatorsApprovedTags(users, approvedTags, approvals);

        address[] memory aliceUser = new address[](1);
        aliceUser[0] = address(alice);

        ILiquidityPool.SourceOfFunds[] memory aliceApprovedTags = new ILiquidityPool.SourceOfFunds[](1);
        aliceApprovedTags[0] = ILiquidityPool.SourceOfFunds.ETHER_FAN;

        bool[] memory aliceApprovals = new bool[](1);
        aliceApprovals[0] = true;
        nodeOperatorManagerInstance.batchUpdateOperatorsApprovedTags(aliceUser, aliceApprovedTags, aliceApprovals);

    }

    function _initReportBlockStamp(IEtherFiOracle.OracleReport memory _report) internal view {
        (uint32 slotFrom, uint32 slotTo, uint32 blockFrom) = etherFiOracleInstance.blockStampForNextReport();
        _report.refSlotFrom = slotFrom;
        _report.refSlotTo = slotTo;
        _report.refBlockFrom = blockFrom;
        _report.refBlockTo = slotTo; //
    }

    function _executeAdminTasks(IEtherFiOracle.OracleReport memory _report) internal {
        _executeAdminTasks(_report, "");
    }

    function _executeAdminTasks(IEtherFiOracle.OracleReport memory _report, string memory _revertMessage) internal {
        bytes[] memory emptyBytes = new bytes[](0);
        _executeAdminTasks(_report, emptyBytes, emptyBytes, _revertMessage);
    }

    /// @dev For a report that fails one of EtherFiAdmin's custom-error checks.
    function _executeAdminTasksRevertingWith(IEtherFiOracle.OracleReport memory _report, bytes4 _revertError) internal {
        _executeAdminTasksExpecting(_report, abi.encodePacked(_revertError));
    }

    function _executeAdminTasks(IEtherFiOracle.OracleReport memory _report, bytes[] memory /*_pubKey*/, bytes[] memory /*_signature*/, string memory _revertMessage) internal {
        bytes memory expected = bytes(_revertMessage).length > 0
            ? abi.encodeWithSelector(EtherFiAdmin.ReportValidationFailed.selector, _revertMessage)
            : bytes("");
        _executeAdminTasksExpecting(_report, expected);
    }

    /// @dev Publishes the report, waits out the post-report delay and runs executeTasks,
    ///      expecting `_expectedRevert` when it is non-empty.
    function _executeAdminTasksExpecting(IEtherFiOracle.OracleReport memory _report, bytes memory _expectedRevert) internal {
        _initReportBlockStamp(_report);
        
        uint32 currentSlot = etherFiOracleInstance.computeSlotAtTimestamp(block.timestamp);
        uint32 currentEpoch = (currentSlot / 32);
        uint32 reportEpoch = (_report.refSlotTo / 32) + 3;
        if (currentEpoch < reportEpoch) { // ensure report is finalized
            uint32 numSlotsToMove = 32 * (reportEpoch - currentEpoch);
            _moveClock(int256(int32(numSlotsToMove)));
        }

        etherFiOracleInstance.verifyReport(_report);

        vm.prank(alice);
        etherFiOracleInstance.submitReport(_report);
        vm.prank(bob);
        etherFiOracleInstance.submitReport(_report);

        int256 offset = int256(int16(etherFiAdminInstance.postReportWaitTimeInSlots()));
        if (offset > 2 * 32) {
            offset -= 2 * 32;
        }
        if (offset > 0) {
            _moveClock(offset);
        }

        if (_expectedRevert.length > 0) {
            vm.expectRevert(_expectedRevert);
        }

        vm.prank(alice);
        etherFiAdminInstance.executeTasks(_report);
    }

    /// @notice Applies a rebase that may exceed the per-report 25 bps positive cap
    ///         (LiquidityPool.MAX_POSITIVE_REBASE_BPS) by splitting a positive rebase
    ///         into sub-cap chunks. `rebase` is purely additive (totalValueOutOfLp += amount),
    ///         so applying the chunks back-to-back leaves the final TVL and share rate
    ///         identical to a single rebase of `_amount` — every post-rebase assertion holds.
    ///         Negative/zero rebases are applied in a single call (no positive cap applies).
    /// @dev Pranks the LP's registered etherFiAdmin contract, so it works in both the unit
    ///      setup and mainnet-fork setups regardless of which instance is wired in.
    function _rebaseUncapped(int128 _amount) internal {
        address admin = liquidityPoolInstance.etherFiAdminContract();
        if (_amount <= 0) {
            vm.prank(admin);
            liquidityPoolInstance.rebase(_amount, 0);
            return;
        }
        uint256 remaining = uint256(uint128(_amount));
        while (remaining > 0) {
            uint256 maxIncrease = (liquidityPoolInstance.getTotalPooledEther()
                * liquidityPoolInstance.MAX_POSITIVE_REBASE_BPS()) / 10_000;
            require(maxIncrease > 0, "_rebaseUncapped: TVL too small for a positive rebase");
            uint256 chunk = remaining < maxIncrease ? remaining : maxIncrease;
            vm.prank(admin);
            liquidityPoolInstance.rebase(int128(uint128(chunk)), 0);
            remaining -= chunk;
        }
    }

    function _emptyOracleReport() internal view returns (IEtherFiOracle.OracleReport memory report) {
        uint256[] memory emptyVals = new uint256[](0);
        uint32[] memory emptyVals32 = new uint32[](0);
        uint32 consensusVersion = etherFiOracleInstance.consensusVersion();
        report = IEtherFiOracle.OracleReport(consensusVersion, 0, 0, 0, 0, 0, 0, emptyVals, 0, 0, new uint256[](0));
    }

    function calculatePermitDigest(address _owner, address spender, uint256 value, uint256 nonce, uint256 deadline, bytes32 domainSeparator) public pure returns (bytes32) {
        bytes32 permitTypehash = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 digest = keccak256(
            abi.encodePacked(
                hex"1901",
                domainSeparator,
                keccak256(abi.encode(permitTypehash, _owner, spender, value, nonce, deadline))
            )
        );
        return digest;
    }

    function createPermitInput(uint256 privKey, address spender, uint256 value, uint256 nonce, uint256 deadline, bytes32 domianSeparator) public returns (ILiquidityPool.PermitInput memory) {
        address _owner = vm.addr(privKey);
        bytes32 digest = calculatePermitDigest(_owner, spender, value, nonce, deadline, domianSeparator);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privKey, digest);
        ILiquidityPool.PermitInput memory permitInput = ILiquidityPool.PermitInput({
            value: value,
            deadline: deadline,
            v: v,
            r: r,
            s: s
        });
        return permitInput;
    }

    function eEth_createPermitInput(uint256 privKey, address spender, uint256 value, uint256 nonce, uint256 deadline, bytes32 domianSeparator) public returns (IeETH.PermitInput memory) {
        address _owner = vm.addr(privKey);
        bytes32 digest = calculatePermitDigest(_owner, spender, value, nonce, deadline, domianSeparator);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privKey, digest);
        IeETH.PermitInput memory permitInput = IeETH.PermitInput({
            value: value,
            deadline: deadline,
            v: v,
            r: r,
            s: s
        });
        return permitInput;
    }

    function weEth_createPermitInput(uint256 privKey, address spender, uint256 value, uint256 nonce, uint256 deadline, bytes32 domianSeparator) public returns (IWeETH.PermitInput memory) {
        address _owner = vm.addr(privKey);
        bytes32 digest = calculatePermitDigest(_owner, spender, value, nonce, deadline, domianSeparator);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privKey, digest);
        IWeETH.PermitInput memory permitInput = IWeETH.PermitInput({
            value: value,
            deadline: deadline,
            v: v,
            r: r,
            s: s
        });
        return permitInput;
    }

    function registerAsBnftHolder(address _user) internal {
        bool registered = liquidityPoolInstance.validatorSpawner(_user);

        vm.expectEmit(true, true, false, true);
        emit LiquidityPool.ValidatorSpawnerRegistered(_user);
        if (!registered) liquidityPoolInstance.registerValidatorSpawner(_user);
    }

    function setUpBnftHolders() internal {
        vm.startPrank(alice);
        registerAsBnftHolder(alice);
        registerAsBnftHolder(greg);
        registerAsBnftHolder(bob);
        registerAsBnftHolder(owner);
        registerAsBnftHolder(shonee);
        registerAsBnftHolder(dan);
        registerAsBnftHolder(elvis);
        registerAsBnftHolder(henry);
        registerAsBnftHolder(address(liquidityPoolInstance));
        vm.stopPrank();

        vm.deal(alice, 100000 ether);
        vm.deal(greg, 100000 ether);
        vm.deal(bob, 100000 ether);
        vm.deal(owner, 100000 ether);
        vm.deal(shonee, 100000 ether);
        vm.deal(dan, 100000 ether);
        vm.deal(elvis, 100000 ether);
        vm.deal(henry, 100000 ether);
        vm.deal(chad, 100000 ether);

        bool registered = liquidityPoolInstance.validatorSpawner(alice);
        assertEq(registered, true);

        registered = liquidityPoolInstance.validatorSpawner(henry);
        assertEq(registered, true);
    }

    // TODO(dave): re-implement with v3 updates
    function depositAndRegisterValidator(bool restaked) public returns (uint256) {
        vm.deal(alice, 33 ether);
        vm.startPrank(alice);

        /*
        // if we call this multiple times in a test, don't blow up
        try  nodeOperatorManagerInstance.registerNodeOperator("fake_ipfs_hash", 10) {
        } catch {}

        // create a new bid
        uint256[] memory createdBids = auctionInstance.createBid{value: 0.1 ether}(1, 0.1 ether);

        // deposit against that bid with restaking enabled
        stakingManagerInstance.batchDepositWithBidIds{value: 32 ether * createdBids.length}(createdBids, restaked);

        // Register the validator and send deposited eth to depositContract/Beaconchain
        // signatures are not checked but roots need to match
        bytes32 depositRoot = generateDepositRoot(
            hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
            hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
            managerInstance.addressToWithdrawalCredentials(managerInstance.etherfiNodeAddress(createdBids[0])),
            32 ether
        );
        IStakingManager.DepositData memory depositData = IStakingManager
            .DepositData({
                publicKey: hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
                signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                depositDataRoot: depositRoot,
                ipfsHashForEncryptedValidatorKey: "validator_unit_tests"
        });
        IStakingManager.DepositData[] memory depositDatas = new IStakingManager.DepositData[](1);
        depositDatas[0] = depositData;
        stakingManagerInstance.batchRegisterValidators(zeroRoot, createdBids, depositDatas);

        vm.stopPrank();
        return createdBids[0];
        */
        return 0;
    }

    function launch_validator() internal returns (uint256[] memory) {
        return launch_validator(2, 0, false, alice);
    }

    function launch_validator(uint256 _numValidators, uint256 _validatorIdToCoUseWithdrawalSafe, bool _isLpBnftHolder) internal returns (uint256[] memory) {
        return launch_validator(_numValidators, _validatorIdToCoUseWithdrawalSafe, _isLpBnftHolder, alice, alice);
    }

    function launch_validator(uint256 _numValidators, uint256 _validatorIdToCoUseWithdrawalSafe, bool _isLpBnftHolder, address _bnftStaker) internal returns (uint256[] memory) {
        return launch_validator(_numValidators, _validatorIdToCoUseWithdrawalSafe, _isLpBnftHolder, _bnftStaker, alice);
    }

    function launch_validator(uint256 _numValidators, uint256 _validatorIdToCoUseWithdrawalSafe, bool _isLpBnftHolder, address _bnftStaker, address _nodeOperator) internal returns (uint256[] memory) {
        bytes32 rootForApproval;

        vm.deal(owner, 10000 ether);
        vm.deal(alice, 10000 ether);
        vm.deal(bob, 10000 ether);
        vm.deal(_bnftStaker, 10000 ether);

        address admin;
        if (block.chainid == 1) {
            admin = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
        } else if (block.chainid == 17000) {
            admin = 0xD0d7F8a5a86d8271ff87ff24145Cf40CEa9F7A39;
        } else {
            admin = alice;
        }
        vm.startPrank(admin);
        registerAsBnftHolder(_nodeOperator);
        // liquidityPoolInstance.updateBnftMode(_isLpBnftHolder);
        vm.stopPrank();

        vm.prank(admin);
        auctionInstance.disableWhitelist();

        vm.startPrank(_nodeOperator);
        if (!nodeOperatorManagerInstance.registered(_nodeOperator)) {
            nodeOperatorManagerInstance.registerNodeOperator(
                _ipfsHash,
                10000
            );
        }
        vm.stopPrank();

        vm.startPrank(admin);
        {
            address[] memory users = new address[](2);
            ILiquidityPool.SourceOfFunds[] memory approvedTags = new ILiquidityPool.SourceOfFunds[](2);
            bool[] memory approvals = new bool[](2);
            users[0] = _nodeOperator;
            users[1] = _nodeOperator;
            approvedTags[0] = ILiquidityPool.SourceOfFunds.EETH;
            approvedTags[1] = ILiquidityPool.SourceOfFunds.ETHER_FAN;
            approvals[0] = true;
            approvals[1] = true;
            nodeOperatorManagerInstance.batchUpdateOperatorsApprovedTags(users, approvedTags, approvals);
        }
        vm.stopPrank();

        vm.startPrank(_nodeOperator);
        uint256[] memory bidIds = auctionInstance.createBid{value: 0.1 ether * _numValidators}(_numValidators, 0.1 ether);
        vm.stopPrank();

        startHoax(bob);
        if (_isLpBnftHolder) {
            liquidityPoolInstance.deposit{value: 32 ether * _numValidators}();
        } else {
            liquidityPoolInstance.deposit{value: 32 ether * _numValidators}();
        }
        vm.stopPrank();

        // TODO(dave): rework test setup
        //vm.prank(_bnftStaker);
        //uint256[] memory newValidators = liquidityPoolInstance.batchDeposit(bidIds, _numValidators, _validatorIdToCoUseWithdrawalSafe);
        //uint256[] memory newValidators = new uint256[](_numValidators);
        uint256[] memory newValidators = bidIds;


        IStakingManager.DepositData[] memory depositDataArray = new IStakingManager.DepositData[](_numValidators);

        bytes32[] memory depositDataRootsForApproval = new bytes32[](_numValidators);
        bytes[] memory pubKey = new bytes[](_numValidators);
        bytes[] memory sig = new bytes[](_numValidators);

        for (uint256 i = 0; i < newValidators.length; i++) {
            address safe = address(managerInstance.getEigenPod(
                newValidators[i]
            ));
            root = generateDepositRoot(
                hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
                hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                managerInstance.addressToWithdrawalCredentials(safe),
                1 ether
            );

            rootForApproval = generateDepositRoot(
                hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
                hex"ad899d85dcfcc2506a8749020752f81353dd87e623b2982b7bbfbbdd7964790eab4e06e226917cba1253f063d64a7e5407d8542776631b96c4cea78e0968833b36d4e0ae0b94de46718f905ca6d9b8279e1044a41875640f8cb34dc3f6e4de65",
                managerInstance.addressToWithdrawalCredentials(safe),
                31 ether
            );

            depositDataRootsForApproval[i] = rootForApproval;

            depositDataArray[i] = IStakingManager.DepositData({
                publicKey: hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c",
                signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                depositDataRoot: root,
                ipfsHashForEncryptedValidatorKey: "test_ipfs"
            });

            sig[i] = hex"ad899d85dcfcc2506a8749020752f81353dd87e623b2982b7bbfbbdd7964790eab4e06e226917cba1253f063d64a7e5407d8542776631b96c4cea78e0968833b36d4e0ae0b94de46718f905ca6d9b8279e1044a41875640f8cb34dc3f6e4de65";
            pubKey[i] = hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c";
        }

        vm.startPrank(_bnftStaker);
        bytes32 depositRoot = zeroRoot;
        // TODO(Dave): fix for new deposit flow
        address fix_nodeAddress = address(0x1234AABB);
        liquidityPoolInstance.batchRegister(depositDataArray, newValidators, fix_nodeAddress);
        vm.stopPrank();

        IStakingManager.ValidatorFunding[] memory fundings = new IStakingManager.ValidatorFunding[](pubKey.length);
        for (uint256 i = 0; i < pubKey.length; i++) {
            fundings[i] = IStakingManager.ValidatorFunding({publicKey: pubKey[i], amount: 31 ether});
        }
        vm.prank(address(etherFiAdminInstance));
        liquidityPoolInstance.fundValidators(fundings);

        return newValidators;
    }

    function _finalizeWithdrawalRequest(uint256 _requestId) internal {
        // finalizeRequests is now permissioned to etherFiAdmin only.
        vm.prank(address(etherFiAdminInstance));
        withdrawRequestNFTInstance.finalizeRequests(_requestId);
        uint128 amount = withdrawRequestNFTInstance.getRequest(_requestId).amountOfEEth;

        if (withdrawRequestNFTInstance.isValid(_requestId)) {
            vm.prank(address(etherFiAdminInstance));
            liquidityPoolInstance.addEthAmountLockedForWithdrawal(amount);
        }
    }

    function _upgrade_multiple_validators_per_safe() internal {
        vm.warp(block.timestamp + 3 days);

        vm.startPrank(0xcdd57D11476c22d265722F68390b036f3DA48c21);
        // ├─ emit TimelockTransaction(target: 0x308861A430be4cce5502d0A12724771Fc6DaF216, value: 0, data: 0x3659cfe6000000000000000000000000d27a57bb8f9b7ec7862df87f5143146c161f5a8b, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x308861A430be4cce5502d0A12724771Fc6DaF216),
                0,
                hex"3659cfe6000000000000000000000000605f17e88027e25e18c95be0d8011ac969426399",
                0x0,
                0x0
            );
        }

        // ├─ emit TimelockTransaction(target: 0x25e821b7197B146F7713C3b89B6A4D83516B912d, value: 0, data: 0x3659cfe6000000000000000000000000b27d4e7b8ff1ef21751b50f3821d99719ad5868f, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x25e821b7197B146F7713C3b89B6A4D83516B912d),
                0,
                hex"3659cfe6000000000000000000000000b27d4e7b8ff1ef21751b50f3821d99719ad5868f",
                0x0,
                0x0
            );
        }
        
        // ├─ emit TimelockTransaction(target: 0x7B5ae07E2AF1C861BcC4736D23f5f66A61E0cA5e, value: 0, data: 0x3659cfe6000000000000000000000000afb82ce44fd8a3431a64742bcd3547eeda1afea7, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x7B5ae07E2AF1C861BcC4736D23f5f66A61E0cA5e),
                0,
                hex"3659cfe6000000000000000000000000afb82ce44fd8a3431a64742bcd3547eeda1afea7",
                0x0,
                0x0
            );
        }
        
        // ├─ emit TimelockTransaction(target: 0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F, value: 0, data: 0x3659cfe6000000000000000000000000d90c5624a52a3bd4ad006d578b00c3ecf8725fda, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F),
                0,
                hex"3659cfe6000000000000000000000000d90c5624a52a3bd4ad006d578b00c3ecf8725fda",
                0x0,
                0x0
            );
        }

        // ├─ emit TimelockTransaction(target: 0x25e821b7197B146F7713C3b89B6A4D83516B912d, value: 0, data: 0x4937097400000000000000000000000052bbf281fbcfa7cf3e9101a52af5dcb32754e3c0, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x25e821b7197B146F7713C3b89B6A4D83516B912d),
                0,
                hex"4937097400000000000000000000000052bbf281fbcfa7cf3e9101a52af5dcb32754e3c0",
                0x0,
                0x0
            );
        }
        
        // ├─ emit TimelockTransaction(target: 0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F, value: 0, data: 0xde5faecc00000000000000000000000039053d51b77dc0d36036fc1fcc8cb819df8ef37a, predecessor: 0x0000000000000000000000000000000000000000000000000000000000000000, salt: 0x0000000000000000000000000000000000000000000000000000000000000000, delay: 259200 [2.592e5])
        {
            etherFiTimelockInstance.execute(
                address(0x8B71140AD2e5d1E7018d2a7f8a288BD3CD38916F),
                0,
                hex"de5faecc00000000000000000000000039053d51b77dc0d36036fc1fcc8cb819df8ef37a",
                0x0,
                0x0
            );
        }
        vm.stopPrank();
    }

    function _upgrade_etherfi_node_contract() internal {

        revert("FILL IN ADDRESSES");
        address eigenPodManager;
        address delegationManager;
        address liquidityPool;
        address etherFiNodesManager;

        EtherFiNode etherFiNode = new EtherFiNode(liquidityPool, etherFiNodesManager, eigenPodManager, delegationManager);
        address newImpl = address(etherFiNode);
        vm.prank(roleRegistryInstance.owner());
        stakingManagerInstance.upgradeEtherFiNode(newImpl);
    }

    function _upgrade_etherfi_nodes_manager_contract() internal {
        address newImpl = address(new EtherFiNodesManager(address(stakingManagerInstance), address(roleRegistryInstance), address(rateLimiterInstance)));
        vm.prank(roleRegistryInstance.owner());
        managerInstance.upgradeTo(newImpl);
    }

    function _upgrade_staking_manager_contract() internal {
        // TODO(dave): fix
        //address newImpl = address(new StakingManager());
        address newImpl = address(0x0);
        vm.prank(roleRegistryInstance.owner());
        stakingManagerInstance.upgradeTo(newImpl);
    }

    function _upgrade_liquidity_pool_contract() internal {
        address newImpl = address(new LiquidityPool(
            ILiquidityPool.ConstructorAddresses({
                stakingManager: address(stakingManagerInstance),
                nodesManager: address(managerInstance),
                eETH: address(eETHInstance),
                withdrawRequestNFT: address(withdrawRequestNFTInstance),
                liquifier: address(liquifierInstance),
                etherFiRedemptionManager: address(etherFiRedemptionManagerInstance),
                roleRegistry: address(roleRegistryInstance),
                priorityWithdrawalQueue: address(priorityQueueInstance),
                blacklister: address(blacklisterInstance),
                etherFiAdminContract: address(etherFiAdminInstance)
            })
        ));
        vm.startPrank(roleRegistryInstance.owner());
        liquidityPoolInstance.upgradeTo(newImpl);
        vm.stopPrank();
    }

    function _upgrade_liquifier() internal {
        address newImpl = address(new Liquifier(ILiquifier.ConstructorAddresses({
            liquidityPool: address(liquidityPoolInstance),
            lidoWithdrawalQueue: address(lidoWithdrawalQueue),
            lido: address(stEth),
            stEth_Eth_Pool: address(stEth_Eth_Pool),
            roleRegistry: address(roleRegistryInstance),
            stEthPriceFeed: stEthChainlinkFeed,
            blacklister: address(blacklisterInstance),
            etherfiRestaker: address(0xA5),
            l1SyncPool: address(0xA6)
        }), 100, LIQUIFIER_STALE_WINDOW, LIQUIFIER_MAX_PRICE_DEVIATION_BPS, STETH_MAX_PRICE_THRESHOLD));
        vm.prank(roleRegistryInstance.owner());
        liquifierInstance.upgradeTo(newImpl);
    }

    function _to_uint256_array(uint256 _value) internal pure returns (uint256[] memory) {
        uint256[] memory array = new uint256[](1);
        array[0] = _value;
        return array;
    }

    // Given two uint256 params (a, b, c),
    // Check if |a-b| <= c
    function _assertWithinRange(uint256 a, uint256 b, uint256 c) internal pure returns (bool) {
        if (a > b) {
            return a - b <= c;
        } else {
            return b - a <= c;
        }
    }

    function _finalizeLidoWithdrawals(uint256[] memory reqIds) internal {
        bytes32 FINALIZE_ROLE = liquifierInstance.lidoWithdrawalQueue().FINALIZE_ROLE();
        address finalize_role = liquifierInstance.lidoWithdrawalQueue().getRoleMember(FINALIZE_ROLE, 0);

        // The redemption is approved by the Lido
        vm.startPrank(finalize_role);
        uint256 currentRate = stEth.getTotalPooledEther() * 1e27 / stEth.getTotalShares();
        (uint256 ethToLock, uint256 sharesToBurn) = liquifierInstance.lidoWithdrawalQueue().prefinalize(reqIds, currentRate);
        liquifierInstance.lidoWithdrawalQueue().finalize(reqIds[reqIds.length-1], currentRate);
        vm.stopPrank();

        // The ether.fi admin claims the finalized withdrawal, which sends the ETH to the liquifier contract
        vm.startPrank(alice);
        uint256 lastCheckPointIndex = liquifierInstance.lidoWithdrawalQueue().getLastCheckpointIndex();
        uint256[] memory hints = liquifierInstance.lidoWithdrawalQueue().findCheckpointHints(reqIds, 1, lastCheckPointIndex);
        etherFiRestakerInstance.stEthClaimWithdrawals(reqIds, hints);

        // The ether.fi admin withdraws the ETH from the liquifier contract to the liquidity pool contract
        etherFiRestakerInstance.withdrawEther();
        vm.stopPrank();
    }

    function _prepareForDepositData(uint256[] memory _validatorIds, uint256 _depositAmount) internal returns (IStakingManager.DepositData[] memory) {
        IStakingManager.DepositData[] memory depositDataArray = new IStakingManager.DepositData[](_validatorIds.length);
        bytes[] memory pubKey = new bytes[](_validatorIds.length);

        for (uint256 i = 0; i < _validatorIds.length; i++) {
            address etherFiNode = managerInstance.etherfiNodeAddress(_validatorIds[i]);
            pubKey[i] = hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c";
            bytes32 root = generateDepositRoot(
                pubKey[i],
                hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                managerInstance.addressToWithdrawalCredentials(etherFiNode),
                _depositAmount
            );

            depositDataArray[i] = IStakingManager.DepositData({
                publicKey: pubKey[i],
                signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                depositDataRoot: root,
                ipfsHashForEncryptedValidatorKey: "test_ipfs"
            });
        }

        return depositDataArray;
    }

    //TODO(dave): why stack too deep here?
    function _prepareForValidatorRegistration(uint256[] memory _validatorIds) internal returns (IStakingManager.DepositData[] memory, bytes32[] memory, bytes[] memory, bytes[] memory pubKey) {
        IStakingManager.DepositData[] memory depositDataArray = new IStakingManager.DepositData[](_validatorIds.length);
        bytes32[] memory depositDataRootsForApproval = new bytes32[](_validatorIds.length);
        bytes[] memory sig = new bytes[](_validatorIds.length);
        bytes[] memory pubKey = new bytes[](_validatorIds.length);
        return (depositDataArray, depositDataRootsForApproval, sig, pubKey);

        /*

        for (uint256 i = 0; i < _validatorIds.length; i++) {
            pubKey[i] = hex"8f9c0aab19ee7586d3d470f132842396af606947a0589382483308fdffdaf544078c3be24210677a9c471ce70b3b4c2c";
            bytes32 root = generateDepositRoot(
                pubKey[i],
                hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                managerInstance.addressToWithdrawalCredentials(managerInstance.etherfiNodeAddress(_validatorIds[i])),
                1 ether
            );
            depositDataArray[i] = IStakingManager.DepositData({
                publicKey: pubKey[i],
                signature: hex"877bee8d83cac8bf46c89ce50215da0b5e370d282bb6c8599aabdbc780c33833687df5e1f5b5c2de8a6cd20b6572c8b0130b1744310a998e1079e3286ff03e18e4f94de8cdebecf3aaac3277b742adb8b0eea074e619c20d13a1dda6cba6e3df",
                depositDataRoot: root,
                ipfsHashForEncryptedValidatorKey: "test_ipfs"
            });

            depositDataRootsForApproval[i] = generateDepositRoot(
                pubKey[i],
                hex"ad899d85dcfcc2506a8749020752f81353dd87e623b2982b7bbfbbdd7964790eab4e06e226917cba1253f063d64a7e5407d8542776631b96c4cea78e0968833b36d4e0ae0b94de46718f905ca6d9b8279e1044a41875640f8cb34dc3f6e4de65",
                managerInstance.addressToWithdrawalCredentials(managerInstance.etherfiNodeAddress(_validatorIds[i])),
                31 ether
            );

            sig[i] = hex"ad899d85dcfcc2506a8749020752f81353dd87e623b2982b7bbfbbdd7964790eab4e06e226917cba1253f063d64a7e5407d8542776631b96c4cea78e0968833b36d4e0ae0b94de46718f905ca6d9b8279e1044a41875640f8cb34dc3f6e4de65";
        
        }

        return (depositDataArray, depositDataRootsForApproval, sig, pubKey);
        */
    }
    function _execute_timelock(address target, bytes memory data, bool _schedule, bool _log_schedule, bool _execute, bool _log_execute) internal {
        if(address(0x9f26d4C958fD811A1F59B01B86Be7dFFc9d20761) == address(etherFiTimelockInstance)) { // 3 Day Timelock
            vm.startPrank(0xcdd57D11476c22d265722F68390b036f3DA48c21);
        } else { // 8hr Timelock
            vm.startPrank(0x2aCA71020De61bb532008049e1Bd41E451aE8AdC);
        }
        bytes32 salt = keccak256(abi.encodePacked(target, data, block.number));
        
        if (_schedule) etherFiTimelockInstance.schedule(target, 0, data, bytes32(0), salt, etherFiTimelockInstance.getMinDelay());
        if (_log_schedule) _output_schedule_txn(target, data, bytes32(0), salt, etherFiTimelockInstance.getMinDelay());

        vm.warp(block.timestamp + etherFiTimelockInstance.getMinDelay());

        if (_execute) etherFiTimelockInstance.execute(target, 0, data, bytes32(0), salt);
        if (_log_execute) _output_execute_timelock_txn(target, data, bytes32(0), salt);

        vm.warp(block.timestamp + 1);
        vm.stopPrank();
    }

    function _batch_execute_timelock(address[] memory targets, bytes[] memory data, uint256[] memory values, bool _schedule, bool _log_schedule, bool _execute, bool _log_execute) internal {
        vm.startPrank(0xcdd57D11476c22d265722F68390b036f3DA48c21);

        bytes32 salt = keccak256(abi.encode(targets, data, block.number));
        if (_schedule) etherFiTimelockInstance.scheduleBatch(targets, values, data, bytes32(0), salt, etherFiTimelockInstance.getMinDelay());
        if (_log_schedule) _batch_output_schedule_txn(targets, data, values, bytes32(0), salt, etherFiTimelockInstance.getMinDelay());

        vm.warp(block.timestamp + etherFiTimelockInstance.getMinDelay());

        if (_execute) etherFiTimelockInstance.executeBatch(targets, values, data, bytes32(0), salt);
        if (_log_execute) _batch_output_execute_timelock_txn(targets, data, values, bytes32(0), salt);

        vm.warp(block.timestamp + 1);
        vm.stopPrank();
    }




    function _20240428_updateDepositCap() internal {
        {
            _execute_timelock(
                0x9FFDF407cDe9a93c47611799DA23924Af3EF764F, 
                hex"3BEB551700000000000000000000000083998E169026136760BE6AF93E776C2F352D4B280000000000000000000000000000000000000000000000000000000000000FA00000000000000000000000000000000000000000000000000000000000004E20", 
                false,
                false,
                true,
                false
            );
        }
        {
            _execute_timelock(
                0x9FFDF407cDe9a93c47611799DA23924Af3EF764F, 
                hex"3BEB5517000000000000000000000000DC400F3DA3EA5DF0B7B6C127AE2E54CE55644CF30000000000000000000000000000000000000000000000000000000000000FA00000000000000000000000000000000000000000000000000000000000004E20", 
                false,
                false,
                true,
                false
            );
        }
    }


    function _output_schedule_txn(address target, bytes memory data, bytes32 predecessor, bytes32 salt, uint256 delay) internal {
        bytes memory txn_data = abi.encodeWithSelector(TimelockController.schedule.selector, target, 0, data, predecessor, salt, delay);
        emit Transaction(address(etherFiTimelockInstance), 0, txn_data);

        string memory obj_k = "timelock_txn";
        stdJson.serialize(obj_k, "to", address(etherFiTimelockInstance));
        stdJson.serialize(obj_k, "value", uint256(0));
        string memory output = stdJson.serialize(obj_k, "data", txn_data);

        string memory prefix = string.concat(vm.toString(block.number), string.concat(".", vm.toString(block.timestamp)));
        string memory output_path = string.concat(string("./release/logs/txns/"), string.concat(prefix, string(".json"))); // releast/logs/$(block_number)_{$(block_timestamp)}json
        vm.createDir("./release/logs/txns", true);
        stdJson.write(output, output_path);
    }

    function _batch_output_schedule_txn(address[] memory targets, bytes[] memory data, uint256[] memory values, bytes32 predecessor, bytes32 salt, uint256 delay) internal {
        bytes memory txn_data = abi.encodeWithSelector(TimelockController.scheduleBatch.selector, targets, values, data, predecessor, salt, delay);
        emit Transaction(address(etherFiTimelockInstance), 0, txn_data);

        string memory obj_k = "timelock_txn";
        stdJson.serialize(obj_k, "to", address(etherFiTimelockInstance));
        stdJson.serialize(obj_k, "value", uint256(0));
        string memory output = stdJson.serialize(obj_k, "data", txn_data);

        string memory prefix = string.concat(vm.toString(block.number), string.concat(".", vm.toString(block.timestamp)));
        string memory output_path = string.concat(string("./release/logs/txns/"), string.concat(prefix, string(".json"))); // releast/logs/$(block_number)_{$(block_timestamp)}json
        vm.createDir("./release/logs/txns", true);
        stdJson.write(output, output_path);
    }

    function _output_execute_timelock_txn(address target, bytes memory data, bytes32 predecessor, bytes32 salt) internal {
        bytes memory txn_data = abi.encodeWithSelector(TimelockController.execute.selector, target, 0, data, predecessor, salt);
        emit Transaction(address(etherFiTimelockInstance), 0, txn_data);

        string memory obj_k = "timelock_txn";
        stdJson.serialize(obj_k, "to", address(etherFiTimelockInstance));
        stdJson.serialize(obj_k, "value", uint256(0));
        string memory output = stdJson.serialize(obj_k, "data", txn_data);

        string memory prefix = string.concat(vm.toString(block.number), string.concat(".", vm.toString(block.timestamp)));
        string memory output_path = string.concat(string("./release/logs/txns/"), string.concat(prefix, string(".json"))); // releast/logs/$(block_number)_{$(block_timestamp)}json
        vm.createDir("./release/logs/txns", true);
        stdJson.write(output, output_path);
    }

    function _batch_output_execute_timelock_txn(address[] memory targets, bytes[] memory data, uint256[] memory values,bytes32 predecessor, bytes32 salt) internal {
        bytes memory txn_data = abi.encodeWithSelector(TimelockController.executeBatch.selector, targets, values, data, predecessor, salt);
        emit Transaction(address(etherFiTimelockInstance), 0, txn_data);

        string memory obj_k = "timelock_txn";
        stdJson.serialize(obj_k, "to", address(etherFiTimelockInstance));
        stdJson.serialize(obj_k, "value", uint256(0));
        string memory output = stdJson.serialize(obj_k, "data", txn_data);

        string memory prefix = string.concat(vm.toString(block.number), string.concat(".", vm.toString(block.timestamp)));
        string memory output_path = string.concat(string("./release/logs/txns/"), string.concat(prefix, string(".json"))); // releast/logs/$(block_number)_{$(block_timestamp)}json
        vm.createDir("./release/logs/txns", true);
        stdJson.write(output, output_path);
    }

    //--------------------------------------------------------------------------------------
    //------------------------------  ROLE-GATE FUZZ HELPERS  ------------------------------
    //--------------------------------------------------------------------------------------
    // Role-gate fuzz tests give a fuzzed caller an exact set of roles. Callers are bound away
    // from addresses that already hold a role, since TestSetup's owner/admin/alice hold many.

    /// @dev Every role RoleRegistry defines; bit i of a role mask selects roles[i].
    function _allRoleIds() internal view returns (bytes32[] memory roles) {
        roles = new bytes32[](9);
        roles[0] = roleRegistryInstance.UPGRADE_TIMELOCK_ROLE();
        roles[1] = roleRegistryInstance.OPERATION_TIMELOCK_ROLE();
        roles[2] = roleRegistryInstance.OPERATION_MULTISIG_ROLE();
        roles[3] = roleRegistryInstance.SUPER_GUARDIAN_ROLE();
        roles[4] = roleRegistryInstance.GUARDIAN_ROLE();
        roles[5] = roleRegistryInstance.ORACLE_OPERATIONS_ROLE();
        roles[6] = roleRegistryInstance.HOUSEKEEPING_OPERATIONS_ROLE();
        roles[7] = roleRegistryInstance.EXECUTOR_OPERATIONS_ROLE();
        roles[8] = roleRegistryInstance.EIGENPOD_OPERATIONS_ROLE();
    }

    /// @dev Rejects a fuzzed caller that is address(0), a precompile, a forge address, or holds any role.
    function _assumeRoleless(address who) internal view {
        assumeNotZeroAddress(who);
        assumeNotPrecompile(who);
        assumeNotForgeAddress(who);
        bytes32[] memory roles = _allRoleIds();
        for (uint256 i = 0; i < roles.length; i++) {
            vm.assume(!roleRegistryInstance.hasRole(roles[i], who));
        }
    }

    /// @dev Grants `who` each role whose bit is set in `mask`, skipping `excluded`.
    function _grantRoleMask(address who, uint256 mask, bytes32 excluded) internal {
        bytes32[] memory roles = _allRoleIds();
        address rrOwner = roleRegistryInstance.owner();
        vm.startPrank(rrOwner);
        for (uint256 i = 0; i < roles.length; i++) {
            if ((mask >> i) & 1 == 1 && roles[i] != excluded) roleRegistryInstance.grantRole(roles[i], who);
        }
        vm.stopPrank();
    }

    /// @dev Grants `who` every role except `excluded`.
    function _grantAllRolesExcept(address who, bytes32 excluded) internal {
        _grantRoleMask(who, type(uint256).max, excluded);
    }

    /// @dev Grants `who` exactly one role.
    function _grantSingleRole(address who, bytes32 role) internal {
        address rrOwner = roleRegistryInstance.owner();
        vm.prank(rrOwner);
        roleRegistryInstance.grantRole(role, who);
    }

    /// @dev Grants the limit-setter roles selected by `roleSet`: 0 none, 1 operating multisig only,
    ///      2 operating timelock only, 3 both. Returns which of the two `who` now holds.
    function _grantLimitRoleSet(address who, uint256 roleSet) internal returns (bool hasTimelock, bool hasMultisig) {
        hasMultisig = roleSet == 1 || roleSet == 3;
        hasTimelock = roleSet == 2 || roleSet == 3;
        if (hasMultisig) _grantSingleRole(who, roleRegistryInstance.OPERATION_MULTISIG_ROLE());
        if (hasTimelock) _grantSingleRole(who, roleRegistryInstance.OPERATION_TIMELOCK_ROLE());
    }

    /// @dev Expects the direction gate's revert on the next call when the caller lacks the role
    ///      for that direction: loosening needs the operating timelock, tightening the multisig.
    function _expectLimitGate(bool loosens, bool hasTimelock, bool hasMultisig) internal returns (bool allowed) {
        allowed = loosens ? hasTimelock : hasMultisig;
        if (!allowed) {
            vm.expectRevert(loosens ? RoleRegistry.OnlyOperatingTimelock.selector : RoleRegistry.OnlyOperatingMultisig.selector);
        }
    }

    function computeAddressByCreate2(address deployer, bytes memory code, bytes32 salt) public view returns (address) {
        // Compute the final address:
        // address = keccak256( 0xff ++ this.address ++ salt ++ keccak256(code))[12:]
        bytes32 hash = keccak256(
            abi.encodePacked(
                bytes1(0xff),
                deployer,
                salt,
                keccak256(code)
            )
        );
        return address(uint160(uint256(hash)));
    }
}
