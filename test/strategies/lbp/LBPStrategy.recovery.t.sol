// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LBPStrategyTestBase} from "./base/LBPStrategyTestBase.sol";
import {LBPStrategy} from "../../../src/strategies/lbp/LBPStrategy.sol";
import {ILBPStrategy} from "../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer, LBPInitializationParams} from "../../../src/interfaces/ILBPInitializer.sol";
import {IDistributorFactory} from "../../../src/interfaces/IDistributorFactory.sol";
import {MigratorParameters, LiquidityAllocationBracket} from "../../../src/libraries/MigratorParams.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockRejectEth} from "test/mocks/MockRejectEth.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

/// @notice Calls requestRecovery() from inside an active PoolManager unlock.
contract UnlockContextRecoveryRequester is IUnlockCallback {
    IPoolManager internal immutable poolManager;
    LBPStrategy internal immutable strategy;
    ILBPInitializer internal immutable initializer;

    constructor(IPoolManager _poolManager, LBPStrategy _strategy, ILBPInitializer _initializer) {
        poolManager = _poolManager;
        strategy = _strategy;
        initializer = _initializer;
    }

    function attack() external {
        poolManager.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        strategy.requestRecovery(initializer);
        return "";
    }
}

/// @title LBPStrategy_Recovery_Test
/// @notice Failed migrates revert until the recipient starts a timer and it elapses.
contract LBPStrategy_Recovery_Test is LBPStrategyTestBase {
    bytes internal constant POSM_REVERT = "POSITION_MANAGER_REVERT";

    function _mockPosmRevert() internal {
        vm.mockCallRevert(
            address(POSITION_MANAGER), abi.encodeWithSelector(IPositionManager.modifyLiquidities.selector), POSM_REVERT
        );
    }

    function _init(MockLBPInitializer initializer) internal pure returns (ILBPInitializer) {
        return ILBPInitializer(address(initializer));
    }

    function _expectMigrated(ILBPInitializer initializer) internal {
        vm.expectEmit(true, false, false, false, address(strategy));
        emit ILBPStrategy.Migrated(
            initializer, PoolKey(Currency.wrap(address(0)), Currency.wrap(address(0)), 0, 0, IHooks(address(0))), 0, ""
        );
    }

    function _expectMigrationFailed(ILBPInitializer initializer, bytes memory reason) internal {
        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.MigrationFailed.selector, initializer, reason));
    }

    /// @dev Request recovery on a failing initializer. Returns the recovery timestamp.
    function _armRecovery(MockLBPInitializer initializer, MigratorParameters memory mp)
        internal
        returns (uint256 recoveryTimestamp)
    {
        _mockPosmRevert();
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));
        recoveryTimestamp = strategy.recoveryTimestamps(_init(initializer));
    }

    // ───────────────────────────── constructor ─────────────────────────────

    function test_recoveryDelay_isSetFromConstructor() public view {
        assertEq(strategy.recoveryDelay(), RECOVERY_DELAY);
    }

    function test_constructor_revertsOnZeroRecoveryDelay() public {
        IDistributorFactory factory_ = strategy.initializerFactory();
        // The hook-address check in the base constructor runs first, so deploy to a valid hook address.
        (, bytes32 salt) = HookMiner.find(
            address(this),
            Hooks.BEFORE_INITIALIZE_FLAG,
            type(LBPStrategy).creationCode,
            abi.encode(POSITION_MANAGER, POOL_MANAGER, factory_, uint256(0))
        );
        vm.expectRevert(ILBPStrategy.ZeroRecoveryDelay.selector);
        new LBPStrategy{salt: salt}(POSITION_MANAGER, POOL_MANAGER, factory_, 0);
    }

    // ───────────────────────────── migrate: default revert ─────────────────────────────

    function test_fuzz_migrate_revertsWithMigrationFailed_whenAttemptFails(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 strategyTokenBefore = token.balanceOf(address(strategy));

        _mockPosmRevert();
        _expectMigrationFailed(_init(initializer), POSM_REVERT);
        strategy.migrate(_init(initializer));

        // Nothing moved and the reservation is still there, so the launch can still be migrated.
        assertEq(_registeredFor(_init(initializer)), address(initializer));
        assertEq(strategy.recoveryTimestamps(_init(initializer)), 0);
        assertEq(mp.recipient.balance, recipientCurrencyBefore);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore);
        assertEq(token.balanceOf(address(strategy)), strategyTokenBefore);
        assertEq(address(initializer).balance, raised);
    }

    function test_fuzz_migrate_succeedsAfterEarlierFailedAttempt(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);

        _mockPosmRevert();
        _expectMigrationFailed(_init(initializer), POSM_REVERT);
        strategy.migrate(_init(initializer));

        vm.clearMockedCalls();
        _expectMigrated(_init(initializer));
        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));
    }

    // ───────────────────────────── requestRecovery: access & timing ─────────────────────────────

    function test_fuzz_requestRecovery_revertsWhenCallerIsNotRecipient(MigrationFuzzParams memory p, address caller)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        vm.assume(caller != mp.recipient);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.OnlyRecipient.selector, caller, mp.recipient));
        vm.prank(caller);
        strategy.requestRecovery(_init(initializer));
    }

    function test_fuzz_requestRecovery_revertsForUnregisteredInitializer(address unregistered) public {
        vm.expectRevert(
            abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, ILBPInitializer(unregistered))
        );
        strategy.requestRecovery(ILBPInitializer(unregistered));
    }

    function test_fuzz_requestRecovery_revertsBeforeMigrationBlock(MigrationFuzzParams memory p, uint64 currentBlock)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        currentBlock = uint64(bound(currentBlock, 0, mp.migrationBlock - 1));
        vm.roll(currentBlock);

        vm.expectRevert(
            abi.encodeWithSelector(ILBPStrategy.MigrationNotYetAllowed.selector, mp.migrationBlock, currentBlock)
        );
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));
    }

    function test_fuzz_requestRecovery_revertsWhenCalledFromActiveUnlock(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));

        UnlockContextRecoveryRequester attacker =
            new UnlockContextRecoveryRequester(POOL_MANAGER, strategy, _init(initializer));
        // Etch the requester over the recipient so msg.sender inside the unlock is the recipient.
        vm.etch(mp.recipient, address(attacker).code);
        // Immutables survive etch because they are baked into the runtime bytecode.

        vm.expectRevert(ILBPStrategy.PoolManagerAlreadyUnlocked.selector);
        UnlockContextRecoveryRequester(mp.recipient).attack();
    }

    // ───────────────────────────── requestRecovery: behavior ─────────────────────────────

    function test_fuzz_requestRecovery_migratesWhenAttemptSucceeds(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));

        _expectMigrated(_init(initializer));
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));

        assertEq(_registeredFor(_init(initializer)), address(0));
        assertEq(strategy.recoveryTimestamps(_init(initializer)), 0, "no timer when migration succeeded");
    }

    function test_fuzz_requestRecovery_armsTimerWhenAttemptFails(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 expectedRecoveryTimestamp = block.timestamp + RECOVERY_DELAY;

        _mockPosmRevert();
        vm.expectEmit(true, false, false, true, address(strategy));
        emit ILBPStrategy.RecoveryRequested(_init(initializer), expectedRecoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));

        assertEq(strategy.recoveryTimestamps(_init(initializer)), expectedRecoveryTimestamp);
        // Timer started; funds and reservation are unchanged.
        assertEq(_registeredFor(_init(initializer)), address(initializer));
        assertEq(mp.recipient.balance, recipientCurrencyBefore);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore);
        assertEq(address(initializer).balance, raised);
    }

    function test_fuzz_requestRecovery_revertsWhenAlreadyRequested(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILBPStrategy.RecoveryAlreadyRequested.selector, _init(initializer), recoveryTimestamp
            )
        );
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));
    }

    // ───────────────────────────── migrate after recovery requested ─────────────────────────────

    function test_fuzz_migrate_stillRevertsBeforeRecoveryTimestamp(MigrationFuzzParams memory p, uint256 secondsElapsed)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        secondsElapsed = bound(secondsElapsed, 0, RECOVERY_DELAY - 1);
        vm.warp(recoveryTimestamp - RECOVERY_DELAY + secondsElapsed);

        _expectMigrationFailed(_init(initializer), POSM_REVERT);
        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(initializer));
    }

    function test_fuzz_migrate_honestMigrationWinsDuringWindow(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.warp(recoveryTimestamp - 1);
        vm.clearMockedCalls();
        _expectMigrated(_init(initializer));
        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));

        // Reservation consumed, so recovery is closed too.
        vm.warp(recoveryTimestamp);
        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, _init(initializer)));
        strategy.migrate(_init(initializer));
    }

    function test_fuzz_migrate_paysOutAfterRecoveryTimestamp_nativeCurrency(
        MigrationFuzzParams memory p,
        uint256 secondsAfter,
        address caller
    ) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        secondsAfter = bound(secondsAfter, 0, type(uint32).max);
        vm.warp(recoveryTimestamp + secondsAfter);

        vm.expectEmit(true, true, false, true, address(strategy));
        emit ILBPStrategy.FundsRecovered(_init(initializer), mp.recipient, mp.reservedTokenAmountForLP);
        vm.prank(caller);
        strategy.migrate(_init(initializer));

        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
        assertEq(address(initializer).balance, 0);
        assertEq(address(strategy).balance, 0);
        assertEq(token.balanceOf(address(strategy)), 0);
    }

    function test_fuzz_migrate_paysOutAfterRecoveryTimestamp_erc20Currency(MigrationFuzzParams memory p) public {
        MockERC20 currencyToken = new MockERC20("Currency", "CUR", type(uint128).max, address(this));

        LiquidityAllocationBracket[] memory bp = _boundBrackets(p.bpParams);
        p.currencyRaised = _boundCurrencyRaised(p.currencyRaised, bp);
        (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock, uint128 auctionSupply) =
            _boundMigratorParams(p);
        p.initialPriceX96 = _boundInitialPriceX96(p.initialPriceX96);
        p.tokensSold = uint128(bound(p.tokensSold, 1, auctionSupply));

        LBPInitializationParams memory lbpParams = LBPInitializationParams({
            initialPriceX96: p.initialPriceX96, tokensSold: p.tokensSold, currencyRaised: p.currencyRaised
        });
        (MockLBPInitializer initializer, MockERC20 token) =
            _initializeWith(mp, totalSupply, endBlock, bp, address(currencyToken), lbpParams);
        deal(address(currencyToken), address(initializer), p.currencyRaised);
        vm.roll(mp.migrationBlock);

        uint256 recipientCurrencyBefore = currencyToken.balanceOf(mp.recipient);
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.expectEmit(true, true, false, true, address(strategy));
        emit ILBPStrategy.FundsRecovered(_init(initializer), mp.recipient, mp.reservedTokenAmountForLP);
        strategy.migrate(_init(initializer));

        assertEq(currencyToken.balanceOf(mp.recipient), recipientCurrencyBefore + p.currencyRaised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
        assertEq(currencyToken.balanceOf(address(initializer)), 0);
        assertEq(currencyToken.balanceOf(address(strategy)), 0);
        assertEq(token.balanceOf(address(strategy)), 0);
    }

    function test_fuzz_migrate_paysOutToEthRejectingRecipientAfterRecoveryBlock(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;

        vm.etch(mp.recipient, type(MockRejectEth).runtimeCode);
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);

        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        strategy.migrate(_init(initializer));

        // Force-send still lands the currency even if receive() reverts.
        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
    }

    function test_fuzz_migrate_afterRecoveryTimestamp_stillMigratesWhenAttemptSucceeds(MigrationFuzzParams memory p)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.warp(recoveryTimestamp);
        vm.clearMockedCalls();
        // Prefer migrate over recovery if it can succeed.
        _expectMigrated(_init(initializer));
        strategy.migrate(_init(initializer));

        assertEq(_registeredFor(_init(initializer)), address(0));
    }

    function test_fuzz_migrate_cannotReMigrateAfterPayout(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, _init(initializer)));
        strategy.migrate(_init(initializer));
    }
}
