// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LBPStrategyTestBase} from "../../../base/LBPStrategyTestBase.sol";
import {ILBPStrategy} from "../../../../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer, LBPInitializationParams} from "../../../../../../src/interfaces/ILBPInitializer.sol";
import {MigratorParameters} from "../../../../../../src/libraries/MigratorParams.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockReentrantInitializer} from "test/mocks/MockReentrantInitializer.sol";
import {MockRejectEth} from "test/mocks/MockRejectEth.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

/// @title RecoverTest
/// @notice BTT tests for LBPStrategy.recover
///
/// recover
/// ├── when initializer is unregistered (migrationBlock == 0)
/// │   └── it reverts with InitializerNotRegistered
/// ├── when caller != recipient
/// │   └── it reverts with OnlyRecipient
/// ├── when recovery was not requested
/// │   └── it reverts with RecoveryNotYetAllowed
/// ├── when block.timestamp < recoveryTimestamp
/// │   └── it reverts with RecoveryNotYetAllowed
/// └── when block.timestamp >= recoveryTimestamp
///     ├── when initializer was already migrated
///     │   └── it reverts with InitializerNotRegistered
///     ├── when initializer was already recovered
///     │   └── it reverts with InitializerNotRegistered
///     └── when the reservation is held
///         ├── it consumes the reservation
///         ├── it sweeps the raised currency from the initializer to recipient
///         ├── it transfers reservedTokenAmountForLP to recipient
///         ├── it emits FundsRecovered
///         ├── when sweepCurrency reenters recover or migrate
///         │   ├── it reverts the reentrant call with Reentrancy
///         │   └── it completes the recovery
///         ├── when the currency is ERC20
///         │   └── it transfers the ERC20 currency to recipient
///         ├── when the recipient rejects ETH
///         │   └── it still delivers the native currency
///         ├── when the strategy already holds currency
///         │   └── it forwards only the amount swept from the initializer
///         └── when the initializer holds no currency
///             └── it transfers only reservedTokenAmountForLP
contract RecoverTest is LBPStrategyTestBase {
    function test_WhenInitializerIsUnregistered(address unregistered) public {
        // it reverts with {InitializerNotRegistered}
        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, unregistered));
        strategy.recover(ILBPInitializer(unregistered));
    }

    function test_WhenCallerIsNotRecipient(MigrationFuzzParams memory p, address caller) public {
        // it reverts with {OnlyRecipient}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        vm.assume(caller != mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.OnlyRecipient.selector, caller, mp.recipient));
        vm.prank(caller);
        strategy.recover(ILBPInitializer(address(initializer)));
    }

    function test_WhenRecoveryWasNotRequested(MigrationFuzzParams memory p, uint64 timestamp) public {
        // it reverts with {RecoveryNotYetAllowed}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        vm.warp(timestamp);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.RecoveryNotYetAllowed.selector, uint256(0), timestamp));
        vm.prank(recipient);
        strategy.recover(ILBPInitializer(address(initializer)));
    }

    function test_WhenTimestampIsLTRecoveryTimestamp(MigrationFuzzParams memory p, uint256 timestamp) public {
        // it reverts with {RecoveryNotYetAllowed}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        timestamp = bound(timestamp, block.timestamp, recoveryTimestamp - 1);
        vm.warp(timestamp);

        vm.expectRevert(
            abi.encodeWithSelector(ILBPStrategy.RecoveryNotYetAllowed.selector, recoveryTimestamp, timestamp)
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));
    }

    modifier whenTimestampIsGTERecoveryTimestamp() {
        _;
    }

    function test_WhenInitializerWasAlreadyMigrated(MigrationFuzzParams memory p)
        public
        whenTimestampIsGTERecoveryTimestamp
    {
        // it reverts with {InitializerNotRegistered}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        // migrate() stays open after requestRecovery(). This migrate() call consumes the reservation.
        vm.clearMockedCalls();
        strategy.migrate(ILBPInitializer(address(initializer)));
        vm.warp(recoveryTimestamp);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILBPStrategy.InitializerNotRegistered.selector, ILBPInitializer(address(initializer))
            )
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));
    }

    function test_WhenInitializerWasAlreadyRecovered(MigrationFuzzParams memory p)
        public
        whenTimestampIsGTERecoveryTimestamp
    {
        // it reverts with {InitializerNotRegistered}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        vm.expectRevert(
            abi.encodeWithSelector(
                ILBPStrategy.InitializerNotRegistered.selector, ILBPInitializer(address(initializer))
            )
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));
    }

    modifier whenReservationIsHeld() {
        _;
    }

    function test_WhenReservationIsHeld_recoversFundsToRecipient(MigrationFuzzParams memory p, uint256 secondsPast)
        public
        whenTimestampIsGTERecoveryTimestamp
        whenReservationIsHeld
    {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(mp.recipient);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp + bound(secondsPast, 0, type(uint32).max));

        // it emits {FundsRecovered}
        vm.expectEmit(true, true, false, true, address(strategy));
        emit ILBPStrategy.FundsRecovered(
            ILBPInitializer(address(initializer)), mp.recipient, raised, mp.reservedTokenAmountForLP
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        // it consumes the reservation
        assertEq(_registeredFor(ILBPInitializer(address(initializer))), address(0));
        // it sweeps the raised currency from the initializer to recipient
        assertEq(address(initializer).balance, 0);
        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        // it transfers reservedTokenAmountForLP to recipient
        assertEq(token.balanceOf(mp.recipient), recipientTokenBefore + mp.reservedTokenAmountForLP);
        assertEq(token.balanceOf(address(strategy)), 0);
    }

    function test_WhenSweepCurrencyReenters_revertsReentrantCall(MigrationFuzzParams memory p, bool viaRecover)
        public
        whenTimestampIsGTERecoveryTimestamp
        whenReservationIsHeld
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        // vm.etch keeps the storage of the initializer. The strategy address is an immutable in the runtime code.
        MockReentrantInitializer reentrant = MockReentrantInitializer(payable(address(initializer)));
        vm.etch(
            address(reentrant),
            address(new MockReentrantInitializer(address(0), address(0), 0, address(0), address(0), 0, 0, strategy))
            .code
        );
        reentrant.setReenterViaRecover(viaRecover);

        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        // it reverts the reentrant call with {Reentrancy}
        assertTrue(reentrant.reentered());
        assertEq(bytes4(reentrant.capturedRevertData()), ReentrancyGuardTransient.Reentrancy.selector);
        // it completes the recovery
        assertEq(_registeredFor(ILBPInitializer(address(initializer))), address(0));
    }

    function test_WhenCurrencyIsERC20_transfersCurrencyToRecipient(MigrationFuzzParams memory p)
        public
        whenTimestampIsGTERecoveryTimestamp
        whenReservationIsHeld
    {
        // it transfers the ERC20 currency to recipient
        MockERC20 currencyToken = new MockERC20("Currency", "CUR", type(uint128).max, address(this));
        uint256 raised = bound(p.currencyRaised, 1, type(uint128).max);
        (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock,) = _boundMigratorParams(p);
        (MockLBPInitializer initializer,) = _initializeWith(
            mp,
            totalSupply,
            endBlock,
            _boundBrackets(p.bpParams),
            address(currencyToken),
            LBPInitializationParams({initialPriceX96: 0, tokensSold: 0, currencyRaised: raised})
        );
        deal(address(currencyToken), address(initializer), raised);
        vm.roll(mp.migrationBlock);
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        assertEq(currencyToken.balanceOf(mp.recipient), raised);
        assertEq(currencyToken.balanceOf(address(initializer)), 0);
        assertEq(currencyToken.balanceOf(address(strategy)), 0);
    }

    function test_WhenRecipientRejectsETH_stillDeliversCurrency(MigrationFuzzParams memory p)
        public
        whenTimestampIsGTERecoveryTimestamp
        whenReservationIsHeld
    {
        // it still delivers the native currency
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        vm.etch(mp.recipient, type(MockRejectEth).runtimeCode);
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
    }

    function test_WhenStrategyAlreadyHoldsCurrency_forwardsOnlySweptAmount(
        MigrationFuzzParams memory p,
        uint256 unrelatedCurrency
    ) public whenTimestampIsGTERecoveryTimestamp whenReservationIsHeld {
        // it forwards only the amount swept from the initializer
        unrelatedCurrency = bound(unrelatedCurrency, 1, type(uint128).max);
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);
        vm.deal(address(strategy), unrelatedCurrency);

        vm.expectEmit(true, true, false, true, address(strategy));
        emit ILBPStrategy.FundsRecovered(
            ILBPInitializer(address(initializer)), mp.recipient, raised, mp.reservedTokenAmountForLP
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        assertEq(mp.recipient.balance, recipientCurrencyBefore + raised);
        assertEq(address(strategy).balance, unrelatedCurrency);
    }

    function test_WhenInitializerHoldsNoCurrency_transfersOnlyTokens(MigrationFuzzParams memory p)
        public
        whenTimestampIsGTERecoveryTimestamp
        whenReservationIsHeld
    {
        // it transfers only reservedTokenAmountForLP
        (MigratorParameters memory mp, uint128 totalSupply, uint64 endBlock,) = _boundMigratorParams(p);
        (MockLBPInitializer initializer, MockERC20 token) =
            _initializeWith(mp, totalSupply, endBlock, _boundBrackets(p.bpParams));
        vm.roll(mp.migrationBlock);
        uint256 recipientCurrencyBefore = mp.recipient.balance;
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);
        vm.warp(recoveryTimestamp);

        vm.expectEmit(true, true, false, true, address(strategy));
        emit ILBPStrategy.FundsRecovered(
            ILBPInitializer(address(initializer)), mp.recipient, 0, mp.reservedTokenAmountForLP
        );
        vm.prank(mp.recipient);
        strategy.recover(ILBPInitializer(address(initializer)));

        assertEq(mp.recipient.balance, recipientCurrencyBefore);
        assertEq(token.balanceOf(mp.recipient), mp.reservedTokenAmountForLP);
    }
}
