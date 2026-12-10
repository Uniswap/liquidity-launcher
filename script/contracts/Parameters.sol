// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IDistributorFactory} from "../../src/interfaces/IDistributorFactory.sol";

struct DeployParameters {
    IPositionManager positionManager;
    IPoolManager poolManager;
    bytes32 salt; // salt required to deploy LBPStrategy contracts to valid v4 hook addresses across chains
    bytes32 initializerHookSalt; // salt required to deploy InitializerHook contracts to valid v4 hook addresses across chains
}

/// @title Parameters
contract Parameters {
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant DEFAULT_CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 public constant DEFAULT_HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG;
    // LBPStrategy initializer factory. Same address and bytecode on every chain in this file (verified with cast codesize).
    IDistributorFactory public constant INITIALIZER_FACTORY =
        IDistributorFactory(0x000000001F26a0044BaA66024e7b6599c61963F8);
    // Default preferred burn address per chain
    address public constant DEFAULT_BURN_ADDRESS = address(0xdead);
    // Mainnet addresses: https://docs.uniswap.org/contracts/v4/deployments#ethereum-1
    IPositionManager public constant MAINNET_POSITION_MANAGER =
        IPositionManager(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    IPoolManager public constant MAINNET_POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);

    // Base addresses: https://docs.uniswap.org/contracts/v4/deployments#base-8453
    IPositionManager public constant BASE_POSITION_MANAGER =
        IPositionManager(0x7C5f5A4bBd8fD63184577525326123B519429bDc);
    IPoolManager public constant BASE_POOL_MANAGER = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);

    // Unichain addresses: https://docs.uniswap.org/contracts/v4/deployments#unichain-130
    IPositionManager public constant UNICHAIN_POSITION_MANAGER =
        IPositionManager(0x4529A01c7A0410167c5740C487A8DE60232617bf);
    IPoolManager public constant UNICHAIN_POOL_MANAGER = IPoolManager(0x1F98400000000000000000000000000000000004);

    // Arbitrum addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#arbitrum-one-42161
    IPositionManager public constant ARBITRUM_POSITION_MANAGER =
        IPositionManager(0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869);
    IPoolManager public constant ARBITRUM_POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);

    // Avalanche addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#avalanche-43114
    IPositionManager public constant AVALANCHE_POSITION_MANAGER =
        IPositionManager(0xB74b1F14d2754AcfcbBe1a221023a5cf50Ab8ACD);
    IPoolManager public constant AVALANCHE_POOL_MANAGER = IPoolManager(0x06380C0e0912312B5150364B9DC4542BA0DbBc85);

    // XLayer addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#x-layer-196
    IPositionManager public constant XLAYER_POSITION_MANAGER =
        IPositionManager(0xcF1EAFC6928dC385A342E7C6491d371d2871458b);
    IPoolManager public constant XLAYER_POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);

    // Robinhood Chain addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#robinhood-chain-4663
    IPositionManager public constant ROBINHOOD_POSITION_MANAGER =
        IPositionManager(0x58daec3116aae6D93017bAAea7749052E8a04fA7);
    IPoolManager public constant ROBINHOOD_POOL_MANAGER = IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);

    // Ink addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#ink-57073
    IPositionManager public constant INK_POSITION_MANAGER =
        IPositionManager(0x1b35d13a2E2528f192637F14B05f0Dc0e7dEB566);
    IPoolManager public constant INK_POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);

    // Arc addresses: https://developers.uniswap.org/docs/protocols/v4/deployments#arc-5042
    IPositionManager public constant ARC_POSITION_MANAGER =
        IPositionManager(0x6049c9a0e26405C0985f9E3685C87d0aE917f82B);
    IPoolManager public constant ARC_POOL_MANAGER = IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);

    // Sepolia addresses: https://docs.uniswap.org/contracts/v4/deployments#sepolia-11155111
    IPositionManager public constant SEPOLIA_POSITION_MANAGER =
        IPositionManager(0x429ba70129df741B2Ca2a85BC3A2a3328e5c09b4);
    IPoolManager public constant SEPOLIA_POOL_MANAGER = IPoolManager(0xE03A1074c86CFeDd5C142C4F04F1a1536e203543);

    // Base Sepolia addresses: https://docs.uniswap.org/contracts/v4/deployments#base-sepolia-84532
    IPositionManager public constant BASE_SEPOLIA_POSITION_MANAGER =
        IPositionManager(0x4B2C77d209D3405F41a037Ec6c77F7F5b8e2ca80);
    IPoolManager public constant BASE_SEPOLIA_POOL_MANAGER = IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408);

    uint256 public constant MAINNET_CHAIN_ID = 1;
    uint256 public constant BASE_CHAIN_ID = 8453;
    uint256 public constant UNICHAIN_CHAIN_ID = 130;
    uint256 public constant ARBITRUM_CHAIN_ID = 42161;
    uint256 public constant AVALANCHE_CHAIN_ID = 43114;
    uint256 public constant XLAYER_CHAIN_ID = 196;
    uint256 public constant ROBINHOOD_CHAIN_ID = 4663;
    uint256 public constant INK_CHAIN_ID = 57073;
    uint256 public constant ARC_CHAIN_ID = 5042;
    uint256 public constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 public constant BASE_SEPOLIA_CHAIN_ID = 84532;

    /// @notice Thrown when parameters are not set for a given chainId
    error ParametersNotSetForChainId(uint256 chainId);

    /// @notice Thrown when a parameter is not set for a given chainId
    error ParameterNotSetForChainId(uint256 chainId, string name);

    mapping(uint256 chainId => DeployParameters) public parameters;
    mapping(uint256 chainId => address) public tokenJar;

    constructor() {
        parameters[MAINNET_CHAIN_ID] = DeployParameters({
            positionManager: MAINNET_POSITION_MANAGER,
            poolManager: MAINNET_POOL_MANAGER,
            salt: 0x860ef77141271e132ad916fbd07f9fd2002a1814cef0d01f76e267a21eb67283,
            initializerHookSalt: 0x00000000000000000000000000000000000000000000000000000000000010a4
        });
        parameters[BASE_CHAIN_ID] = DeployParameters({
            positionManager: BASE_POSITION_MANAGER,
            poolManager: BASE_POOL_MANAGER,
            salt: 0x2bfa94b3e1e9818054d23a6450028b930c2603101f1a24221369eeaa22ae4bd7,
            initializerHookSalt: 0x00000000000000000000000000000000000000000000000000000000000088ce
        });
        parameters[UNICHAIN_CHAIN_ID] = DeployParameters({
            positionManager: UNICHAIN_POSITION_MANAGER,
            poolManager: UNICHAIN_POOL_MANAGER,
            salt: 0x75b0b8fab1c0fc8876ab878a395f7ab918894f1ffc5992af7df91163d568c539,
            initializerHookSalt: 0x0000000000000000000000000000000000000000000000000000000000001046
        });
        parameters[ARBITRUM_CHAIN_ID] = DeployParameters({
            positionManager: ARBITRUM_POSITION_MANAGER,
            poolManager: ARBITRUM_POOL_MANAGER,
            salt: 0xd8d725c90e07127dbef4935a492c7837dadfe49e0ba69c88d232c290569779e9,
            initializerHookSalt: 0x000000000000000000000000000000000000000000000000000000000000515e
        });
        parameters[AVALANCHE_CHAIN_ID] = DeployParameters({
            positionManager: AVALANCHE_POSITION_MANAGER,
            poolManager: AVALANCHE_POOL_MANAGER,
            salt: 0x517c8642392941dc5024a4a8f4a98766828c96a301debf482c5b01c92f0cbb5d,
            initializerHookSalt: 0x0000000000000000000000000000000000000000000000000000000000000d67
        });
        parameters[XLAYER_CHAIN_ID] = DeployParameters({
            positionManager: XLAYER_POSITION_MANAGER,
            poolManager: XLAYER_POOL_MANAGER,
            salt: 0xeb534c0ced3ebc759cc64ea5b085fb17907c8ee45eeb36fad7aeca4aa5215fa3,
            initializerHookSalt: 0x000000000000000000000000000000000000000000000000000000000000df03
        });
        parameters[ROBINHOOD_CHAIN_ID] = DeployParameters({
            positionManager: ROBINHOOD_POSITION_MANAGER,
            poolManager: ROBINHOOD_POOL_MANAGER,
            salt: 0x327df08a5594e23d1b066f6278b823c107d0d0fe0612f387dd185ae7dfedc645,
            initializerHookSalt: 0x000000000000000000000000000000000000000000000000000000000000247f
        });
        parameters[INK_CHAIN_ID] = DeployParameters({
            positionManager: INK_POSITION_MANAGER,
            poolManager: INK_POOL_MANAGER,
            salt: 0xd67643838592fbbb2ea395543ae0249b789622e4fc8e9bfc5d3603f36bfe2da9,
            initializerHookSalt: 0x000000000000000000000000000000000000000000000000000000000000ae2a
        });
        parameters[ARC_CHAIN_ID] = DeployParameters({
            positionManager: ARC_POSITION_MANAGER,
            poolManager: ARC_POOL_MANAGER,
            salt: 0x298d938d1d2f3e641cf1eac6d257f4bbd125e7dd7383d1e8734ff69e142b4247,
            initializerHookSalt: 0x000000000000000000000000000000000000000000000000000000000000403b
        });
        parameters[SEPOLIA_CHAIN_ID] = DeployParameters({
            positionManager: SEPOLIA_POSITION_MANAGER,
            poolManager: SEPOLIA_POOL_MANAGER,
            salt: 0x1c65c6a4bc68337f9fd32ece159c84d16b8a559ac484f9ab0f21ca80497d9878,
            initializerHookSalt: 0x0000000000000000000000000000000000000000000000000000000000000edf
        });
        parameters[BASE_SEPOLIA_CHAIN_ID] = DeployParameters({
            positionManager: BASE_SEPOLIA_POSITION_MANAGER,
            poolManager: BASE_SEPOLIA_POOL_MANAGER,
            salt: 0x46738d2db73e9104ff369b9113cba2dd5debeb47bd49c308461611912f947c40,
            initializerHookSalt: 0x0000000000000000000000000000000000000000000000000000000000011e77
        });

        // Set token jar addresses

        // https://github.com/Uniswap/protocol-fees#robinhood-chain-chain-id-4663
        tokenJar[ROBINHOOD_CHAIN_ID] = 0x2aC03e14Cfe755426DaAEe0a4994184Ce81482F8;
        // Not deployed yet, update and redeploy once protocol fees are live on Arc
        tokenJar[ARC_CHAIN_ID] = DEFAULT_BURN_ADDRESS;
    }

    function getParameters(uint256 chainId) public view returns (DeployParameters memory) {
        DeployParameters memory params = parameters[chainId];
        if (address(params.positionManager) == address(0) || address(params.poolManager) == address(0)) {
            revert ParametersNotSetForChainId(chainId);
        }
        return params;
    }

    function getTokenJar(uint256 chainId) public view returns (address tokenJarAddress) {
        tokenJarAddress = tokenJar[chainId];
        if (tokenJarAddress == address(0)) {
            revert ParameterNotSetForChainId(chainId, "tokenJar");
        }
    }
}
