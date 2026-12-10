// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {LBPStrategy} from "../../../../src/strategies/lbp/LBPStrategy.sol";
import {ILBPStrategy} from "../../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer, LBPInitializationParams} from "../../../../src/interfaces/ILBPInitializer.sol";
import {IDistributorFactory} from "../../../../src/interfaces/IDistributorFactory.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockInitializerFactory} from "test/mocks/MockInitializerFactory.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PositionManager} from "@uniswap/v4-periphery/src/PositionManager.sol";
import {PositionDefinition, CurrencyAmounts} from "../../../../src/types/PositionPlannerTypes.sol";
import {PositionPlanner} from "../../../../src/libraries/PositionPlanner.sol";
import {PositionPlannerFuzzHelpers} from "test/shared/PositionPlannerFuzzHelpers.sol";
import {
    MigratorParams,
    MigratorParameters,
    PoolParameters,
    LiquidityAllocationBracket
} from "src/libraries/MigratorParams.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {TokenPricing} from "../../../../src/libraries/TokenPricing.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

/// @notice Base test contract for LBPStrategy tests.
/// Uses local v4 PoolManager and PositionManager deployments at canonical addresses.
/// Uses mock initializer (MockInitializerFactory + MockLBPInitializer) for auction simulation.
abstract contract LBPStrategyTestBase is Test {
    using PoolIdLibrary for PoolKey;

    // Canonical v4 deployment addresses
    IPoolManager constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IPositionManager constant POSITION_MANAGER = IPositionManager(0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e);
    LBPStrategy strategy;
    MockInitializerFactory factory;

    address owner;
    address recipient = makeAddr("recipient");
    address tokensRecipient = makeAddr("tokensRecipient");
    address positionRecipient = makeAddr("positionRecipient");

    bytes internal constant POSM_REVERT = "POSITION_MANAGER_REVERT";
    /// @dev Must be equal to the private LBPStrategy.MAX_RECOVERY_REASON_LENGTH
    uint256 internal constant MAX_REASON_LENGTH = 512;

    /// @notice Raw fuzz inputs for LP allocation bracket generation — pass this as a fuzz parameter
    struct BracketFuzzParams {
        uint8 count;
        uint24 rate0;
        uint24 rate1;
        uint24 rate2;
        uint128 threshold0;
        uint128 threshold1;
    }

    /// @notice Fuzz params for all LBPStrategy tests.
    /// Tests that only need migrator params can ignore currencyRaised/initialPriceX96/tokensSold.
    struct MigrationFuzzParams {
        uint64 endBlock;
        uint64 migrationBlock;
        PoolParameters poolParameters;
        uint128 reservedTokenAmountForLP;
        uint128 auctionSupply;
        BracketFuzzParams bpParams;
        uint256 currencyRaised;
        uint160 initialPriceX96;
        uint128 tokensSold;
        PositionDefinition[] positionDefinitions;
    }

    function setUp() public virtual {
        owner = address(this);

        deployCodeTo("lib/v4-core/src/PoolManager.sol:PoolManager", abi.encode(owner), address(POOL_MANAGER));
        deployCodeTo(
            "lib/v4-periphery/src/PositionManager.sol:PositionManager",
            abi.encode(POOL_MANAGER, address(0), uint256(0), address(0), address(0)),
            address(POSITION_MANAGER)
        );

        factory = new MockInitializerFactory(address(0));

        bytes memory constructorArgs = abi.encode(POSITION_MANAGER, POOL_MANAGER, IDistributorFactory(address(factory)));
        (address strategyAddress, bytes32 salt) =
            HookMiner.find(address(this), Hooks.BEFORE_INITIALIZE_FLAG, type(LBPStrategy).creationCode, constructorArgs);

        strategy = new LBPStrategy{salt: salt}(POSITION_MANAGER, POOL_MANAGER, IDistributorFactory(address(factory)));

        assertEq(address(strategy), strategyAddress);
        assertEq(uint160(address(strategy)) & Hooks.ALL_HOOK_MASK, Hooks.BEFORE_INITIALIZE_FLAG);

        factory.setStrategyAddress(address(strategy));
        factory.setTokensRecipient(tokensRecipient);
    }

    /// @notice One-liner for a happy-path migration setup: bounds all fuzz params, deploys and funds
    /// the initializer, and rolls to the migration block. Use _boundMigratorParams + _initializeWith
    /// directly when you need to customize the migration inputs (e.g., zero currency, ERC20 currency).
    function _setupForMigration(MigrationFuzzParams memory p)
        internal
        returns (MockLBPInitializer initializer, MockERC20 token)
    {
        LiquidityAllocationBracket[] memory brackets = _boundBrackets(p.bpParams);
        p.currencyRaised = _boundCurrencyRaised(p.currencyRaised, brackets);
        return _setupForMigrationWithSchedule(p, brackets, p.currencyRaised);
    }

    /// @notice Happy-path migration setup with a single bracket that allocates 100% of the raise to LP.
    /// The whole raise is the LP budget; whatever the plan does not consume is still swept to the recipient.
    function _setupForFullLpMigration(MigrationFuzzParams memory p)
        internal
        returns (MockLBPInitializer initializer, MockERC20 token)
    {
        LiquidityAllocationBracket[] memory brackets = _fullLpBrackets();
        p.currencyRaised = _boundCurrencyRaised(p.currencyRaised, brackets);
        return _setupForMigrationWithSchedule(p, brackets, p.currencyRaised);
    }

    /// @notice Like _setupForMigration, but lets the caller pass an explicit bracket schedule and
    /// currencyRaised. Use when the test needs to control the bracket shape (e.g., specific rate/threshold)
    /// or the raise amount (e.g., int128.max edge cases) rather than fuzz-derived values.
    function _setupForMigrationWithSchedule(
        MigrationFuzzParams memory p,
        LiquidityAllocationBracket[] memory brackets,
        uint256 currencyRaised
    ) internal returns (MockLBPInitializer initializer, MockERC20 token) {
        (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock, uint128 auctionSupply) =
            _boundMigratorParams(p);
        p.initialPriceX96 = _boundInitialPriceX96(p.initialPriceX96);
        p.tokensSold = uint128(bound(p.tokensSold, 1, auctionSupply));

        LBPInitializationParams memory lbpParams = LBPInitializationParams({
            initialPriceX96: p.initialPriceX96, tokensSold: p.tokensSold, currencyRaised: currencyRaised
        });
        (initializer, token) = _initializeWith(mp, totalSupply, endBlock, brackets, address(0), lbpParams);
        if (currencyRaised > 0) {
            vm.deal(address(initializer), currencyRaised);
        }
        vm.roll(mp.migrationBlock);
    }

    /// @notice Deploys an initializer with the given (already-bounded) MigratorParameters and bracket schedule.
    /// Use for tests that don't need to migrate (e.g., initializeDistribution-only tests) — lbpParams
    /// default to zero. For migration tests, use the 6-arg overload to bake the auction outputs in at deploy.
    function _initializeWith(
        MigratorParameters memory mp,
        uint128 totalSupply,
        uint64 endBlock,
        LiquidityAllocationBracket[] memory brackets
    ) internal returns (MockLBPInitializer initializer, MockERC20 token) {
        return _initializeWith(
            mp,
            totalSupply,
            endBlock,
            brackets,
            address(0),
            LBPInitializationParams({initialPriceX96: 0, tokensSold: 0, currencyRaised: 0})
        );
    }

    /// @notice Overload that takes auction currency
    function _initializeWith(
        MigratorParameters memory mp,
        uint128 totalSupply,
        uint64 endBlock,
        LiquidityAllocationBracket[] memory brackets,
        address currency,
        LBPInitializationParams memory lbpParams
    ) internal returns (MockLBPInitializer initializer, MockERC20 token) {
        token = new MockERC20("Test Token", "TT", totalSupply, address(this));
        mp.token = address(token);
        mp.currency = currency;
        bytes memory configData =
            _encodeConfigData(mp, brackets, _encodeMockInitializerParams(endBlock, currency, lbpParams));
        // Mirror the production launcher flow: approve the strategy, then call initializeDistribution.
        // The strategy pulls auctionSupply into the initializer and reservedTokenAmountForLP into itself.
        token.approve(address(strategy), totalSupply);
        strategy.initializeDistribution(address(token), totalSupply, configData, bytes32(0));
        initializer = factory.deployedInitializer();
    }

    /// @notice Bounds the migrator-related fields of MigrationFuzzParams into valid MigratorParameters.
    /// Does NOT touch currencyRaised/initialPriceX96/tokensSold — use _setupForMigration for that.
    /// The returned MigratorParameters has an empty lpAllocationSchedule; callers populate it via _encodeConfigData.
    function _boundMigratorParams(MigrationFuzzParams memory p)
        internal
        view
        returns (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock, uint128 auctionSupply)
    {
        p.poolParameters.fee = uint24(bound(p.poolParameters.fee, 0, LPFeeLibrary.MAX_LP_FEE));
        p.poolParameters.tickSpacing =
            int24(bound(p.poolParameters.tickSpacing, TickMath.MIN_TICK_SPACING, TickMath.MAX_TICK_SPACING));
        // initializer's MAX_TOTAL_SUPPLY is 1 << 100, which bounds auctionSupply
        auctionSupply = uint128(bound(p.auctionSupply, 1, uint128(1 << 100)));
        // reservedTokenAmountForLP must fit in int128 (v4 delta limit, enforced by MigratorParams.validate)
        p.reservedTokenAmountForLP =
            uint128(bound(p.reservedTokenAmountForLP, 1 ether, uint128(type(int128).max) - auctionSupply));
        totalSupply = p.reservedTokenAmountForLP + auctionSupply;
        // endBlock must be < migrationBlock (validated by _validateInitializer)
        p.endBlock = uint64(bound(p.endBlock, uint64(block.number), type(uint64).max - 1));
        p.migrationBlock = uint64(bound(p.migrationBlock, p.endBlock + 1, type(uint64).max));
        endBlock = p.endBlock;

        mp = MigratorParameters({
            token: address(0),
            currency: address(0),
            migrationBlock: p.migrationBlock,
            reservedTokenAmountForLP: p.reservedTokenAmountForLP,
            recipient: recipient,
            positionRecipient: positionRecipient,
            poolParameters: PoolParameters({
                fee: p.poolParameters.fee, tickSpacing: p.poolParameters.tickSpacing, hook: address(0)
            }),
            positionDefinitions: _boundPositionDefinitions(
                p.positionDefinitions, _boundInitialPriceX96(p.initialPriceX96), p.poolParameters.tickSpacing
            ),
            lpAllocationSchedule: new bytes(0)
        });
    }

    /// @notice Bounds fuzzed position inputs into a valid migration-safe position plan.
    function _boundPositionDefinitions(
        PositionDefinition[] memory definitions,
        uint160 initialPriceX96,
        int24 tickSpacing
    ) internal pure returns (bytes memory) {
        uint160 initialSqrtPriceX96 = TokenPricing.convertToSqrtPriceX96(
            TokenPricing.convertToPriceX192(initialPriceX96, true)
        );
        int24 currentTick = TickMath.getTickAtSqrtPrice(initialSqrtPriceX96);

        return abi.encode(PositionPlannerFuzzHelpers.boundPositionDefinitions(definitions, currentTick, tickSpacing));
    }

    /// @notice Bounds raw fuzz inputs into a valid LP allocation bracket array (1-3 brackets)
    /// @return brackets Valid brackets with first lowerThreshold = 0, strictly ascending lowerThresholds, and rates in [1, MigratorParams.MAX_BRACKET_RATE]
    function _boundBrackets(BracketFuzzParams memory p)
        internal
        pure
        returns (LiquidityAllocationBracket[] memory brackets)
    {
        uint256 count = bound(p.count, 1, 3);
        brackets = new LiquidityAllocationBracket[](count);

        uint24 r0 = uint24(bound(p.rate0, 1, MigratorParams.MAX_BRACKET_RATE));

        if (count == 1) {
            brackets[0] = LiquidityAllocationBracket({lowerThreshold: 0, rate: r0});
        } else if (count == 2) {
            uint24 r1 = uint24(bound(p.rate1, 1, MigratorParams.MAX_BRACKET_RATE));
            uint128 t1 = uint128(bound(p.threshold0, 1, type(uint128).max));
            brackets[0] = LiquidityAllocationBracket({lowerThreshold: 0, rate: r0});
            brackets[1] = LiquidityAllocationBracket({lowerThreshold: t1, rate: r1});
        } else {
            uint24 r1 = uint24(bound(p.rate1, 1, MigratorParams.MAX_BRACKET_RATE));
            uint24 r2 = uint24(bound(p.rate2, 1, MigratorParams.MAX_BRACKET_RATE));
            uint128 t1 = uint128(bound(p.threshold0, 1, type(uint128).max - 1));
            uint128 t2 = uint128(bound(p.threshold1, t1 + 1, type(uint128).max));
            brackets[0] = LiquidityAllocationBracket({lowerThreshold: 0, rate: r0});
            brackets[1] = LiquidityAllocationBracket({lowerThreshold: t1, rate: r1});
            brackets[2] = LiquidityAllocationBracket({lowerThreshold: t2, rate: r2});
        }
    }

    /// @notice A single-bracket schedule at MAX_BRACKET_RATE: every unit of raised currency goes to LP.
    function _fullLpBrackets() internal pure returns (LiquidityAllocationBracket[] memory brackets) {
        brackets = new LiquidityAllocationBracket[](1);
        brackets[0] = LiquidityAllocationBracket({lowerThreshold: 0, rate: MigratorParams.MAX_BRACKET_RATE});
    }

    /// @notice The native currency the strategy sweeps to the recipient for a registered, funded initializer.
    /// @dev Mirrors tryMigrate: the bracket schedule sets the LP currency budget (capped at int128.max), and
    /// PositionPlanner.resolve decides how much of that budget the positions consume. The token side or a
    /// tick-range cap can bind first, so the sweep is `currencyRaised - consumed`, not `currencyRaised - budget`.
    /// It is zero only when the schedule allocates 100% AND the plan consumes the whole budget.
    function _expectedCurrencySweep(MockLBPInitializer initializer) internal view returns (uint256) {
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        LBPInitializationParams memory lbpParams = initializer.lbpInitializationParams();

        uint256 lpBudget = _expectedLpCurrencyAmount(
            lbpParams.currencyRaised, abi.decode(mp.lpAllocationSchedule, (LiquidityAllocationBracket[]))
        );
        if (lpBudget > uint128(type(int128).max)) lpBudget = uint128(type(int128).max);

        bool currencyIsCurrency0 = mp.currency < mp.token;
        uint160 sqrtPriceX96 = TokenPricing.convertToSqrtPriceX96(
            TokenPricing.convertToPriceX192(lbpParams.initialPriceX96, currencyIsCurrency0)
        );
        (, CurrencyAmounts memory remaining) = PositionPlanner.resolve(
            abi.decode(mp.positionDefinitions, (PositionDefinition[])),
            sqrtPriceX96,
            mp.poolParameters.tickSpacing,
            CurrencyAmounts({
                amount0: currencyIsCurrency0 ? lpBudget : mp.reservedTokenAmountForLP,
                amount1: currencyIsCurrency0 ? mp.reservedTokenAmountForLP : lpBudget
            }),
            mp.positionRecipient
        );
        uint256 consumed = lpBudget - (currencyIsCurrency0 ? remaining.amount0 : remaining.amount1);
        return lbpParams.currencyRaised - consumed;
    }

    /// @notice Builds the initializerParams bytes the mock factory consumes
    function _encodeMockInitializerParams(uint64 endBlock, address currency, LBPInitializationParams memory lbpParams)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(endBlock, currency, lbpParams);
    }

    /// @notice Encodes MigratorParameters (with embedded abi-encoded schedule) + initializerParams into configData.
    /// @dev Populates mp.lpAllocationSchedule from the supplied brackets. The caller is responsible
    /// for setting mp.token and mp.currency — the strategy validates them at registration against
    /// the function-param token and the freshly deployed initializer's getters.
    function _encodeConfigData(
        MigratorParameters memory mp,
        LiquidityAllocationBracket[] memory brackets,
        bytes memory initializerParams
    ) internal pure returns (bytes memory) {
        mp.lpAllocationSchedule = abi.encode(brackets);
        return abi.encode(mp, initializerParams);
    }

    /// @notice Bounds currencyRaised into a range that produces non-zero LP and migrates cleanly.
    /// Lower bound: minimum currencyRaised that yields >= 1 LP (some brackets may round to 0).
    /// Upper bound: int128.max — v4's PoolManager._accountDelta uses int128 for currency deltas.
    /// The cap-and-sweep path for currencyRaised > int128.max is covered by test_currencyAmountCappedAtInt128Max.
    function _boundCurrencyRaised(uint256 _currencyRaised, LiquidityAllocationBracket[] memory _brackets)
        internal
        pure
        returns (uint256)
    {
        uint256 minCurrency = _minCurrencyForNonZeroLp(_brackets);
        if (minCurrency < 1 ether) minCurrency = 1 ether;
        return bound(_currencyRaised, minCurrency, uint256(uint128(type(int128).max)));
    }

    /// @notice Finds the minimum currencyRaised such that the schedule's total LP is >= 1.
    /// For each bracket, computes how much currency must flow INTO it to produce >= 1 LP, and how
    /// much currency the bracket can actually hold. Returns at the first bracket where the latter
    /// covers the former.
    function _minCurrencyForNonZeroLp(LiquidityAllocationBracket[] memory _brackets) internal pure returns (uint256) {
        uint256 len = _brackets.length;
        uint256 maxRate = MigratorParams.MAX_BRACKET_RATE;

        for (uint256 i = 0; i < len; i++) {
            uint24 rate = _brackets[i].rate;
            if (rate == 0) continue;

            uint256 lowerThreshold = _brackets[i].lowerThreshold;
            // Min currency inside this bracket so floor(amount * rate / maxRate) >= 1.
            uint256 minAmountInBracket = maxRate / rate + 1;
            // Last bracket has unbounded capacity; middle brackets are capped by the next threshold.
            uint256 capacity =
                i == len - 1 ? type(uint256).max : uint256(_brackets[i + 1].lowerThreshold) - lowerThreshold;

            if (capacity >= minAmountInBracket) {
                return lowerThreshold + minAmountInBracket;
            }
        }
        revert(); // Should never reach here
    }

    /// @notice Reference implementation of LBPStrategy._calculateCurrencyAmountForLp.
    /// @dev Mirrors the contract's bracket iteration: each non-last bracket allocates
    /// min(remaining, bracketSize) at its rate, last bracket's rate applies to all remaining.
    /// Tests use this to assert the exact LP currency budget the strategy will plan against.
    function _expectedLpCurrencyAmount(uint256 currencyAmount, LiquidityAllocationBracket[] memory _brackets)
        internal
        pure
        returns (uint256 lpAmount)
    {
        uint256 remaining = currencyAmount;
        uint256 count = _brackets.length;

        for (uint256 i = 0; i < count; i++) {
            uint24 rate = _brackets[i].rate;

            if (i == count - 1) {
                lpAmount += FullMath.mulDiv(remaining, rate, MigratorParams.MAX_BRACKET_RATE);
                break;
            }

            uint256 bracketSize = uint256(_brackets[i + 1].lowerThreshold) - uint256(_brackets[i].lowerThreshold);
            uint256 bracketAmount = remaining > bracketSize ? bracketSize : remaining;
            lpAmount += FullMath.mulDiv(bracketAmount, rate, MigratorParams.MAX_BRACKET_RATE);
            remaining -= bracketAmount;

            if (remaining == 0) break;
        }
    }

    /// @notice Bounds initialPriceX96 to avoid overflow in TokenPricing.convertToPriceX192.
    /// When currencyIsCurrency0, the price is inverted: Q192/price. This reverts with PriceTooHigh
    /// when the inverse exceeds uint160.max, i.e. when price <= Q192 / uint160.max ≈ 2^32.
    /// The +1 gives us the first price where the inverse fits in uint160.
    function _boundInitialPriceX96(uint160 _initialPriceX96) internal pure returns (uint160) {
        uint256 minPrice = (uint256(1) << 192) / type(uint160).max + 1;
        return uint160(bound(_initialPriceX96, minPrice, type(uint160).max));
    }

    /// @notice Builds the v4 PoolKey for a (currency, token, fee, tickSpacing, hook) tuple, mirroring
    /// the strategy's currency-ordering. Used to derive the reserved poolId for assertions.
    function _poolKey(address currency, address token, uint24 fee, int24 tickSpacing, address hook)
        internal
        pure
        returns (PoolKey memory key)
    {
        Currency c = Currency.wrap(currency);
        Currency t = Currency.wrap(token);
        key = PoolKey({
            currency0: c < t ? c : t, currency1: c < t ? t : c, fee: fee, tickSpacing: tickSpacing, hooks: IHooks(hook)
        });
    }

    /// @notice The poolId the strategy reserved for an initializer (derived from its stored params).
    function _poolIdFor(ILBPInitializer initializer) internal view returns (PoolId) {
        MigratorParameters memory mp = strategy.initializers(initializer);
        return _poolKey(
                mp.currency, mp.token, mp.poolParameters.fee, mp.poolParameters.tickSpacing, mp.poolParameters.hook
            )
            .toId();
    }

    /// @notice The initializer currently registered for an initializer's reserved poolId
    /// (address(0) once consumed by migrate). Replaces the removed `reserves` accessor in assertions.
    function _registeredFor(ILBPInitializer initializer) internal view returns (address) {
        return strategy.registeredPoolIds(_poolIdFor(initializer));
    }

    function _mockPosmRevert() internal {
        vm.mockCallRevert(
            address(POSITION_MANAGER), abi.encodeWithSelector(IPositionManager.modifyLiquidities.selector), POSM_REVERT
        );
    }

    /// @notice Makes PositionManager.modifyLiquidities revert, then calls requestRecovery as the recipient.
    /// Returns the recovery timestamp.
    function _armRecovery(MockLBPInitializer initializer, MigratorParameters memory mp)
        internal
        returns (uint256 recoveryTimestamp)
    {
        _mockPosmRevert();
        vm.prank(mp.recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
        recoveryTimestamp = strategy.recoveryTimestamps(ILBPInitializer(address(initializer)));
    }
}
