// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LBPStrategyTestBase} from "./base/LBPStrategyTestBase.sol";
import {ILBPStrategy} from "../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer} from "../../../src/interfaces/ILBPInitializer.sol";
import {MigratorParameters} from "../../../src/libraries/MigratorParams.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

/// @title LBPStrategy_Recovery_Test
/// @notice A failed migrate reverts. The recipient requests recovery, waits out the delay, then recovers.
/// @dev Access/timing cases for requestRecovery and recover live in BTT. This file keeps cross-cutting
///      migrate/recover interactions (including large revert-data gas behavior).
contract LBPStrategy_Recovery_Test is LBPStrategyTestBase {
    /// @dev Large enough that an unbounded copy and emit runs out of gas under REQUEST_RECOVERY_GAS
    uint256 internal constant MAX_REVERT_DATA_LENGTH = 1_500_000;
    /// @dev Below the 2^24 transaction gas cap (EIP-7825)
    uint256 internal constant REQUEST_RECOVERY_GAS = 16_000_000;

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

    // ───────────────────────────── requestRecovery: behavior ─────────────────────────────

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

    function test_fuzz_migrate_revertsAfterRecover(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(_init(initializer));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.recover(_init(initializer));

        _expectNotRegistered(_init(initializer));
        strategy.migrate(_init(initializer));
    }

    // ───────────────────────────── recover: payout ─────────────────────────────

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
}
