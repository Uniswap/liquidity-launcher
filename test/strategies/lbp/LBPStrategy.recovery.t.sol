// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LBPStrategyTestBase} from "./base/LBPStrategyTestBase.sol";
import {LBPStrategy} from "../../../src/strategies/lbp/LBPStrategy.sol";
import {ILBPStrategy} from "../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer, LBPInitializationParams} from "../../../src/interfaces/ILBPInitializer.sol";
import {MigratorParameters, LiquidityAllocationBracket} from "../../../src/libraries/MigratorParams.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockReentrantInitializer} from "test/mocks/MockReentrantInitializer.sol";
import {MockRejectEth} from "test/mocks/MockRejectEth.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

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
/// @notice A failed migrate reverts. The recipient requests recovery, waits out the delay, then recovers.
contract LBPStrategy_Recovery_Test is LBPStrategyTestBase {
    bytes internal constant POSM_REVERT = "POSITION_MANAGER_REVERT";
    /// @dev Mirrors the strategy's cap on revert data copied into RecoveryRequested
    uint256 internal constant MAX_REASON_LENGTH = 512;
    /// @dev Large enough that an unbounded copy and emit runs out of gas under REQUEST_RECOVERY_GAS
    uint256 internal constant MAX_REVERT_DATA_LENGTH = 1_500_000;
    /// @dev Below the 2^24 transaction gas cap (EIP-7825)
    uint256 internal constant REQUEST_RECOVERY_GAS = 16_000_000;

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

    function _expectNotRegistered(ILBPInitializer initializer) internal {
        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, initializer));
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

    function test_recoveryDelay_isOneDay() public view {
        assertEq(strategy.RECOVERY_DELAY(), 1 days);
    }

    // ───────────────────────────── migrate: reverts on failure ─────────────────────────────

    function test_fuzz_migrate_revertsWithUnderlyingReason_whenAttemptFails(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 strategyTokenBefore = token.balanceOf(address(strategy));

        _mockPosmRevert();
        vm.expectRevert(POSM_REVERT);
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
        vm.expectRevert(POSM_REVERT);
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
        _expectNotRegistered(ILBPInitializer(unregistered));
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

    function test_fuzz_requestRecovery_revertsAfterSuccessfulMigration(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));

        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));

        // The reservation is consumed, so no timer may be armed for a migrated launch.
        _expectNotRegistered(_init(initializer));
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));
        assertEq(strategy.recoveryTimestamps(_init(initializer)), 0);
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
        uint256 expectedRecoveryTimestamp = block.timestamp + strategy.RECOVERY_DELAY();

        _mockPosmRevert();
        vm.expectEmit(true, false, false, true, address(strategy));
        emit ILBPStrategy.RecoveryRequested(_init(initializer), expectedRecoveryTimestamp, POSM_REVERT);
        vm.prank(mp.recipient);
        strategy.requestRecovery(_init(initializer));

        assertEq(strategy.recoveryTimestamps(_init(initializer)), expectedRecoveryTimestamp);
        // Timer started; funds and reservation are unchanged.
        assertEq(_registeredFor(_init(initializer)), address(initializer));
        assertEq(mp.recipient.balance, recipientCurrencyBefore);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore);
        assertEq(address(initializer).balance, raised);
    }

    function test_fuzz_requestRecovery_largeRevertDataArmsTimer(MigrationFuzzParams memory p, uint256 revertDataLength)
        public
    {
        revertDataLength = bound(revertDataLength, 0, MAX_REVERT_DATA_LENGTH);
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 expectedRecoveryTimestamp = block.timestamp + strategy.RECOVERY_DELAY();

        bytes memory revertData = new bytes(revertDataLength);
        uint256 reasonLength = revertDataLength < MAX_REASON_LENGTH ? revertDataLength : MAX_REASON_LENGTH;
        bytes memory expectedReason = new bytes(reasonLength);
        for (uint256 i; i < reasonLength; ++i) {
            revertData[i] = bytes1(uint8(i + 1));
            expectedReason[i] = revertData[i];
        }
        vm.mockCallRevert(
            address(POSITION_MANAGER), abi.encodeWithSelector(IPositionManager.modifyLiquidities.selector), revertData
        );

        vm.expectEmit(true, false, false, true, address(strategy));
        emit ILBPStrategy.RecoveryRequested(_init(initializer), expectedRecoveryTimestamp, expectedReason);
        vm.prank(mp.recipient);
        strategy.requestRecovery{gas: REQUEST_RECOVERY_GAS}(_init(initializer));

        assertEq(strategy.recoveryTimestamps(_init(initializer)), expectedRecoveryTimestamp);
        assertEq(_registeredFor(_init(initializer)), address(initializer));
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

        secondsElapsed = bound(secondsElapsed, 0, strategy.RECOVERY_DELAY() - 1);
        vm.warp(recoveryTimestamp - strategy.RECOVERY_DELAY() + secondsElapsed);

        vm.expectRevert(POSM_REVERT);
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
        _expectNotRegistered(_init(initializer));
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));
    }

    function test_fuzz_migrate_afterRecoveryTimestamp_stillMigratesWhenAttemptSucceeds(MigrationFuzzParams memory p)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.warp(recoveryTimestamp);
        vm.clearMockedCalls();
        // migrate() stays open after the timer expires. The first call to consume the reservation wins.
        _expectMigrated(_init(initializer));
        strategy.migrate(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));

        _expectNotRegistered(_init(initializer));
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));
    }

    // ───────────────────────────── recover: access & timing ─────────────────────────────

    function test_fuzz_recover_revertsForUnregisteredInitializer(address unregistered) public {
        _expectNotRegistered(ILBPInitializer(unregistered));
        strategy.recover(ILBPInitializer(unregistered));
    }

    function test_fuzz_recover_revertsWhenCallerIsNotRecipient(MigrationFuzzParams memory p, address caller) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        vm.assume(caller != mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.OnlyRecipient.selector, caller, mp.recipient));
        vm.prank(caller);
        strategy.recover(_init(initializer));
    }

    function test_fuzz_recover_revertsWhenNotRequested(MigrationFuzzParams memory p, uint256 secondsAfter) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));

        // No request was made, so no amount of waiting opens recovery.
        secondsAfter = bound(secondsAfter, 0, type(uint32).max);
        vm.warp(block.timestamp + secondsAfter);

        vm.expectRevert(
            abi.encodeWithSelector(ILBPStrategy.RecoveryNotYetAllowed.selector, uint256(0), block.timestamp)
        );
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(initializer));
    }

    function test_fuzz_recover_revertsBeforeRecoveryTimestamp(MigrationFuzzParams memory p, uint256 secondsElapsed)
        public
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        secondsElapsed = bound(secondsElapsed, 0, strategy.RECOVERY_DELAY() - 1);
        uint256 current = recoveryTimestamp - strategy.RECOVERY_DELAY() + secondsElapsed;
        vm.warp(current);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.RecoveryNotYetAllowed.selector, recoveryTimestamp, current));
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(initializer));
    }

    // ───────────────────────────── recover: payout ─────────────────────────────

    function test_fuzz_recover_paysOutAfterRecoveryTimestamp_nativeCurrency(
        MigrationFuzzParams memory p,
        uint256 secondsAfter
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
        emit ILBPStrategy.FundsRecovered(_init(initializer), mp.recipient, raised, mp.reservedTokenAmountForLP);
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
        assertEq(address(initializer).balance, 0);
        assertEq(address(strategy).balance, 0);
        assertEq(token.balanceOf(address(strategy)), 0);
    }

    function test_fuzz_recover_paysOutAfterRecoveryTimestamp_erc20Currency(MigrationFuzzParams memory p) public {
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
        emit ILBPStrategy.FundsRecovered(
            _init(initializer), mp.recipient, p.currencyRaised, mp.reservedTokenAmountForLP
        );
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        assertEq(currencyToken.balanceOf(mp.recipient), recipientCurrencyBefore + p.currencyRaised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
        assertEq(currencyToken.balanceOf(address(initializer)), 0);
        assertEq(currencyToken.balanceOf(address(strategy)), 0);
        assertEq(token.balanceOf(address(strategy)), 0);
    }

    function test_fuzz_recover_paysOutToEthRejectingRecipient(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;

        vm.etch(mp.recipient, type(MockRejectEth).runtimeCode);
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);

        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        // Force-send still lands the currency even if receive() reverts.
        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
    }

    function test_fuzz_recover_succeedsEvenWhenMigrateWouldSucceed(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.warp(recoveryTimestamp);
        // The PositionManager is healthy again. recover() does not try to migrate; the timer alone decides.
        vm.clearMockedCalls();
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(_registeredFor(_init(initializer)), address(0));
    }

    function test_fuzz_recover_isOneShot(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));
        assertEq(_registeredFor(_init(initializer)), address(0));

        _expectNotRegistered(_init(initializer));
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        _expectNotRegistered(_init(initializer));
        strategy.migrate(_init(initializer));
    }

    // ───────────────────────────── recover: reentrancy ─────────────────────────────

    function test_fuzz_recover_reentrantSweepCurrency_revertsWithReentrancy(
        MigrationFuzzParams memory p,
        bool viaRecover
    ) public {
        LiquidityAllocationBracket[] memory brackets = _boundBrackets(p.bpParams);
        p.currencyRaised = _boundCurrencyRaised(p.currencyRaised, brackets);
        (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock, uint128 auctionSupply) =
            _boundMigratorParams(p);
        p.initialPriceX96 = _boundInitialPriceX96(p.initialPriceX96);
        p.tokensSold = uint128(bound(p.tokensSold, 1, auctionSupply));

        MockERC20 token = new MockERC20("T", "T", totalSupply, address(this));
        MockReentrantInitializer reentrant = new MockReentrantInitializer(
            address(token),
            address(0),
            totalSupply,
            tokensRecipient,
            address(strategy),
            0,
            endBlock,
            ILBPStrategy(strategy)
        );
        reentrant.setReenterViaRecover(viaRecover);
        LBPInitializationParams memory lbpParams = LBPInitializationParams({
            initialPriceX96: p.initialPriceX96, tokensSold: p.tokensSold, currencyRaised: p.currencyRaised
        });
        reentrant.setLbpInitializationParams(lbpParams);
        factory.setOverrideInitializer(MockLBPInitializer(payable(address(reentrant))));

        token.approve(address(strategy), totalSupply);
        mp.token = address(token);
        bytes memory configData =
            _encodeConfigData(mp, brackets, _encodeMockInitializerParams(endBlock, address(0), lbpParams));
        strategy.initializeDistribution(address(token), totalSupply, configData, bytes32(0));

        vm.deal(address(reentrant), p.currencyRaised);
        vm.roll(mp.migrationBlock);

        // The failed attempt inside requestRecovery reverts wholesale, so the mock's reentered flag resets.
        uint256 recoveryTimestamp = _armRecovery(MockLBPInitializer(payable(address(reentrant))), mp);
        assertFalse(reentrant.reentered());

        vm.warp(recoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(reentrant)));

        assertTrue(reentrant.reentered(), "inner reentrant call did not fire");
        assertEq(
            bytes4(reentrant.capturedRevertData()),
            ReentrancyGuardTransient.Reentrancy.selector,
            "expected inner reentrant call to revert with Reentrancy"
        );
        assertEq(_registeredFor(ILBPInitializer(address(reentrant))), address(0));
    }
}
