// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {LBPStrategyTestBase} from "../../../base/LBPStrategyTestBase.sol";
import {ILBPStrategy} from "../../../../../../src/interfaces/ILBPStrategy.sol";
import {ILBPInitializer} from "../../../../../../src/interfaces/ILBPInitializer.sol";
import {MigratorParameters} from "../../../../../../src/libraries/MigratorParams.sol";
import {MockLBPInitializer} from "test/mocks/MockLBPInitializer.sol";
import {MockReentrantInitializer} from "test/mocks/MockReentrantInitializer.sol";
import {MockERC20} from "test/mocks/MockERC20.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IMsgSender} from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

/// @title RequestRecoveryTest
/// @notice BTT tests for LBPStrategy.requestRecovery
///
/// requestRecovery
/// ├── when the PoolManager is unlocked
/// │   └── it reverts with PoolManagerAlreadyUnlocked
/// ├── when the PositionManager locker is set
/// │   ├── it reverts with PositionManagerLocked
/// │   └── it does not set a recovery timestamp
/// ├── when another strategy call holds the reentrancy guard
/// │   ├── it reverts with Reentrancy
/// │   └── it does not set a recovery timestamp
/// ├── when initializer is unregistered (migrationBlock == 0)
/// │   └── it reverts with InitializerNotRegistered
/// ├── when block.number < migrationBlock
/// │   └── it reverts with MigrationNotYetAllowed
/// └── when block.number >= migrationBlock
///     ├── when caller != recipient
///     │   └── it reverts with OnlyRecipient
///     ├── when recovery was already requested
///     │   └── it reverts with RecoveryAlreadyRequested
///     ├── when initializer was already migrated
///     │   └── it reverts with InitializerNotRegistered
///     └── when the reservation is held
///         ├── when the migrate attempt succeeds
///         │   ├── it migrates the initializer
///         │   └── it does not set a recovery timestamp
///         └── when the migrate attempt reverts
///             ├── it sets the recovery timestamp to block.timestamp + RECOVERY_DELAY
///             ├── it emits RecoveryRequested with the revert data
///             ├── it leaves funds and the reservation untouched
///             └── when the revert data is longer than 512 bytes
///                 └── it emits only the first 512 bytes
contract RequestRecoveryTest is LBPStrategyTestBase, IUnlockCallback {
    /// @notice Calls requestRecovery as the recipient while the PoolManager is unlocked
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        vm.prank(recipient);
        strategy.requestRecovery(abi.decode(data, (ILBPInitializer)));
        return "";
    }

    function test_WhenPoolManagerIsUnlocked(MigrationFuzzParams memory p) public {
        // it reverts with {PoolManagerAlreadyUnlocked}
        (MockLBPInitializer initializer,) = _setupForMigration(p);

        vm.expectRevert(ILBPStrategy.PoolManagerAlreadyUnlocked.selector);
        POOL_MANAGER.unlock(abi.encode(initializer));
    }

    function test_WhenPositionManagerLockerIsSet(MigrationFuzzParams memory p) public {
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        vm.mockCall(
            address(POSITION_MANAGER),
            abi.encodeWithSelector(IMsgSender.msgSender.selector),
            abi.encode(address(0xBEEF))
        );

        // it reverts with {PositionManagerLocked}
        vm.expectRevert(ILBPStrategy.PositionManagerLocked.selector);
        vm.prank(recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));

        // it does not set a recovery timestamp
        assertEq(strategy.recoveryTimestamps(ILBPInitializer(address(initializer))), 0);
        assertEq(_registeredFor(ILBPInitializer(address(initializer))), address(initializer));
    }

    function test_WhenStrategyReentrancyGuardIsHeld(MigrationFuzzParams memory p) public {
        // The initializer of launch A is the recipient of launch B. It calls requestRecovery(B) from
        // inside migrate(A), after the external lock checks pass.
        // Keep migration block A far below uint64 max, so that launch B can open one block after it.
        p.endBlock = uint64(bound(p.endBlock, block.number, type(uint32).max));
        p.migrationBlock = uint64(bound(p.migrationBlock, p.endBlock + 1, uint64(type(uint32).max) + 1));
        (MockLBPInitializer initializerA,) = _setupForMigration(p);

        (MigratorParameters memory mpB, uint128 totalSupplyB,,) = _boundMigratorParams(p);
        mpB.recipient = address(initializerA);
        mpB.migrationBlock = uint64(block.number) + 1;
        (MockLBPInitializer initializerB,) =
            _initializeWith(mpB, totalSupplyB, uint64(block.number), _boundBrackets(p.bpParams));
        vm.roll(mpB.migrationBlock);

        // vm.etch keeps the storage of the initializer. The strategy address is an immutable in the runtime code.
        MockReentrantInitializer reentrant = MockReentrantInitializer(payable(address(initializerA)));
        vm.etch(
            address(reentrant),
            address(new MockReentrantInitializer(address(0), address(0), 0, address(0), address(0), 0, 0, strategy))
            .code
        );
        reentrant.setReenterViaRequestRecovery(ILBPInitializer(address(initializerB)));

        strategy.migrate(ILBPInitializer(address(initializerA)));

        // it reverts with {Reentrancy}
        assertTrue(reentrant.reentered());
        assertEq(bytes4(reentrant.capturedRevertData()), ReentrancyGuardTransient.Reentrancy.selector);

        // it does not set a recovery timestamp
        assertEq(strategy.recoveryTimestamps(ILBPInitializer(address(initializerB))), 0);
        assertEq(_registeredFor(ILBPInitializer(address(initializerB))), address(initializerB));
    }

    function test_WhenInitializerIsUnregistered(address unregistered) public {
        // it reverts with {InitializerNotRegistered}
        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.InitializerNotRegistered.selector, unregistered));
        strategy.requestRecovery(ILBPInitializer(unregistered));
    }

    function test_WhenBlockIsLTMigrationBlock(MigrationFuzzParams memory p, uint64 currentBlock) public {
        // it reverts with {MigrationNotYetAllowed}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        currentBlock = uint64(bound(currentBlock, 0, mp.migrationBlock - 1));
        vm.roll(currentBlock);

        vm.expectRevert(
            abi.encodeWithSelector(ILBPStrategy.MigrationNotYetAllowed.selector, mp.migrationBlock, currentBlock)
        );
        vm.prank(mp.recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
    }

    modifier whenBlockIsGTEMigrationBlock() {
        _;
    }

    function test_WhenCallerIsNotRecipient(MigrationFuzzParams memory p, address caller)
        public
        whenBlockIsGTEMigrationBlock
    {
        // it reverts with {OnlyRecipient}
        vm.assume(caller != recipient);
        (MockLBPInitializer initializer,) = _setupForMigration(p);

        vm.expectRevert(abi.encodeWithSelector(ILBPStrategy.OnlyRecipient.selector, caller, recipient));
        vm.prank(caller);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
    }

    function test_WhenRecoveryWasAlreadyRequested(MigrationFuzzParams memory p) public whenBlockIsGTEMigrationBlock {
        // it reverts with {RecoveryAlreadyRequested}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        MigratorParameters memory mp = strategy.initializers(ILBPInitializer(address(initializer)));
        uint256 recoveryTimestamp = _armRecovery(initializer, mp);

        vm.expectRevert(
            abi.encodeWithSelector(
                ILBPStrategy.RecoveryAlreadyRequested.selector, ILBPInitializer(address(initializer)), recoveryTimestamp
            )
        );
        vm.prank(mp.recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
    }

    function test_WhenInitializerWasAlreadyMigrated(MigrationFuzzParams memory p) public whenBlockIsGTEMigrationBlock {
        // it reverts with {InitializerNotRegistered}
        (MockLBPInitializer initializer,) = _setupForMigration(p);
        strategy.migrate(ILBPInitializer(address(initializer)));

        vm.expectRevert(
            abi.encodeWithSelector(
                ILBPStrategy.InitializerNotRegistered.selector, ILBPInitializer(address(initializer))
            )
        );
        vm.prank(recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
    }

    modifier whenReservationIsHeld() {
        _;
    }

    function test_WhenMigrateAttemptSucceeds_migratesWithoutTimer(MigrationFuzzParams memory p)
        public
        whenBlockIsGTEMigrationBlock
        whenReservationIsHeld
    {
        (MockLBPInitializer initializer,) = _setupForMigration(p);

        // it migrates the initializer
        vm.expectEmit(true, false, false, false, address(strategy));
        emit ILBPStrategy.Migrated(
            ILBPInitializer(address(initializer)),
            PoolKey(Currency.wrap(address(0)), Currency.wrap(address(0)), 0, 0, IHooks(address(0))),
            0,
            bytes("")
        );
        vm.prank(recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
        assertEq(_registeredFor(ILBPInitializer(address(initializer))), address(0));

        // it does not set a recovery timestamp
        assertEq(strategy.recoveryTimestamps(ILBPInitializer(address(initializer))), 0);
    }

    modifier whenMigrateAttemptReverts() {
        _;
    }

    function test_WhenMigrateAttemptReverts_startsRecoveryTimer(MigrationFuzzParams memory p, uint64 timestamp)
        public
        whenBlockIsGTEMigrationBlock
        whenReservationIsHeld
        whenMigrateAttemptReverts
    {
        (MockLBPInitializer initializer, MockERC20 token) = _setupForMigration(p);
        uint256 raised = initializer.lbpInitializationParams().currencyRaised;
        uint256 recipientCurrencyBefore = recipient.balance;
        uint256 recipientTokenBefore = token.balanceOf(recipient);
        uint256 strategyTokenBefore = token.balanceOf(address(strategy));
        vm.warp(timestamp);
        uint256 expectedRecoveryTimestamp = uint256(timestamp) + strategy.RECOVERY_DELAY();
        _mockPosmRevert();

        // it emits {RecoveryRequested} with the revert data
        vm.expectEmit(true, false, false, true, address(strategy));
        emit ILBPStrategy.RecoveryRequested(
            ILBPInitializer(address(initializer)), expectedRecoveryTimestamp, POSM_REVERT
        );
        vm.prank(recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));

        // it sets the recovery timestamp to block.timestamp + RECOVERY_DELAY
        assertEq(strategy.recoveryTimestamps(ILBPInitializer(address(initializer))), expectedRecoveryTimestamp);

        // it leaves funds and the reservation untouched
        assertEq(_registeredFor(ILBPInitializer(address(initializer))), address(initializer));
        assertEq(address(initializer).balance, raised);
        assertEq(recipient.balance, recipientCurrencyBefore);
        assertEq(token.balanceOf(recipient), recipientTokenBefore);
        assertEq(token.balanceOf(address(strategy)), strategyTokenBefore);
    }

    function test_WhenRevertDataIsLongerThan512Bytes_truncatesReason(
        MigrationFuzzParams memory p,
        uint256 revertDataLength
    ) public whenBlockIsGTEMigrationBlock whenReservationIsHeld whenMigrateAttemptReverts {
        // it emits only the first 512 bytes
        revertDataLength = bound(revertDataLength, MAX_REASON_LENGTH + 1, 4 * MAX_REASON_LENGTH);
        (MockLBPInitializer initializer,) = _setupForMigration(p);

        bytes memory revertData = new bytes(revertDataLength);
        bytes memory expectedReason = new bytes(MAX_REASON_LENGTH);
        for (uint256 i; i < revertDataLength; ++i) {
            revertData[i] = bytes1(uint8(i + 1));
            if (i < MAX_REASON_LENGTH) expectedReason[i] = revertData[i];
        }
        vm.mockCallRevert(
            address(POSITION_MANAGER), abi.encodeWithSelector(IPositionManager.modifyLiquidities.selector), revertData
        );

        vm.expectEmit(true, false, false, true, address(strategy));
        emit ILBPStrategy.RecoveryRequested(
            ILBPInitializer(address(initializer)), block.timestamp + strategy.RECOVERY_DELAY(), expectedReason
        );
        vm.prank(recipient);
        strategy.requestRecovery(ILBPInitializer(address(initializer)));
    }
}
