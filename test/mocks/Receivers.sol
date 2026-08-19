// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TetheraEscrow} from "../../src/TetheraEscrow.sol";

/// @notice Refuses every incoming TRX. The classic push-payment griefer.
contract RejectingReceiver {
    receive() external payable {
        revert("nope");
    }
}

/// @notice Rejects the payout, then changes its mind and pulls it later.
contract PickyReceiver {
    bool public accepting;

    function setAccepting(bool value) external {
        accepting = value;
    }

    function claimFrom(TetheraEscrow escrow, address token) external returns (uint256) {
        return escrow.claim(token);
    }

    receive() external payable {
        require(accepting, "not now");
    }
}

/// @notice A payee that tries to re-enter the escrow while being paid.
contract ReentrantPayee {
    TetheraEscrow public immutable escrow;
    bytes32 public ownDeal;
    bytes32 public victimDeal;
    uint256 public reentryAttempts;
    bool public lastReentrySucceeded;

    constructor(TetheraEscrow escrow_) {
        escrow = escrow_;
    }

    function arm(bytes32 ownDeal_, bytes32 victimDeal_) external {
        ownDeal = ownDeal_;
        victimDeal = victimDeal_;
    }

    receive() external payable {
        if (victimDeal == bytes32(0) || reentryAttempts > 0) return;
        ++reentryAttempts;
        // Cross-function: a guard on `release` alone would not stop this one.
        try escrow.refund(victimDeal) {
            lastReentrySucceeded = true;
        } catch {
            lastReentrySucceeded = false;
        }
    }
}
