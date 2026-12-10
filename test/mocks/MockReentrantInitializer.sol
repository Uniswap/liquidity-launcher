// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ILBPInitializer} from "../../src/interfaces/ILBPInitializer.sol";
import {ILBPStrategy} from "../../src/interfaces/ILBPStrategy.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockLBPInitializer} from "./MockLBPInitializer.sol";

/// @notice Adversarial initializer that reenters the strategy from inside `sweepCurrency`.
/// By default it reenters `strategy.migrate(self)`. With `setReenterViaRecover(true)` it reenters
/// `strategy.recover(self)` instead. With `setReenterViaRequestRecovery(target)` it reenters
/// `strategy.requestRecovery(target)`. Each inner call must revert with ReentrancyGuardTransient.Reentrancy before
/// it reaches any reservation/state checks.
contract MockReentrantInitializer is MockLBPInitializer {
    using CurrencyLibrary for Currency;

    ILBPStrategy public immutable strategy;

    bool public reentered;
    bool public reenterViaRecover;
    ILBPInitializer public requestRecoveryTarget;
    bytes public capturedRevertData;

    constructor(
        address _token,
        address _currency,
        uint128 _totalSupply,
        address _tokensRecipient,
        address _fundsRecipient,
        uint64 _startBlock,
        uint64 _endBlock,
        ILBPStrategy _strategy
    ) MockLBPInitializer(_token, _currency, _totalSupply, _tokensRecipient, _fundsRecipient, _startBlock, _endBlock) {
        strategy = _strategy;
    }

    function setReenterViaRecover(bool _viaRecover) external {
        reenterViaRecover = _viaRecover;
    }

    function setReenterViaRequestRecovery(ILBPInitializer _target) external {
        requestRecoveryTarget = _target;
    }

    function sweepCurrency() external override {
        sweepCurrencyCalled = true;
        if (!reentered) {
            reentered = true;
            // Attempt a reentrant call on self and capture the revert reason.
            if (address(requestRecoveryTarget) != address(0)) {
                try strategy.requestRecovery(requestRecoveryTarget) {
                    capturedRevertData = hex"";
                } catch (bytes memory reason) {
                    capturedRevertData = reason;
                }
            } else if (reenterViaRecover) {
                try strategy.recover(ILBPInitializer(address(this))) {
                    capturedRevertData = hex"";
                } catch (bytes memory reason) {
                    capturedRevertData = reason;
                }
            } else {
                try strategy.migrate(ILBPInitializer(address(this))) {
                    capturedRevertData = hex"";
                } catch (bytes memory reason) {
                    capturedRevertData = reason;
                }
            }
        }
        // Honest sweep so the outer migrate's CurrencyRaisedMismatch check passes.
        Currency c = Currency.wrap(currency);
        uint256 balance = c.balanceOfSelf();
        if (balance > 0) {
            c.transfer(msg.sender, balance);
        }
    }
}
