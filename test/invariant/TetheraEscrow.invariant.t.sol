// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";

import {TetheraEscrow} from "../../src/TetheraEscrow.sol";
import {MockUSDT} from "../mocks/Tokens.sol";
import {EscrowHandler} from "./EscrowHandler.sol";

/// @notice The properties that must hold no matter what order anything happens in.
contract TetheraEscrowInvariantTest is Test {
    TetheraEscrow internal escrow;
    MockUSDT internal usdt;
    EscrowHandler internal handler;

    address internal owner = makeAddr("owner");
    address internal feeCollector = makeAddr("feeCollector");

    address[3] internal signerAddresses;
    uint256[3] internal signerKeys;

    function setUp() public {
        vm.warp(1_760_000_000);
        _buildSigners();

        address[] memory list = new address[](3);
        for (uint256 i; i < 3; ++i) {
            list[i] = signerAddresses[i];
        }

        escrow = new TetheraEscrow(owner, feeCollector, list, 2);
        usdt = new MockUSDT();
        handler = new EscrowHandler(escrow, usdt, signerAddresses, signerKeys);

        targetContract(address(handler));
    }

    /// The escrow always holds at least what it owes -- deals plus deferred payouts.
    function invariant_SolventInNative() public view {
        assertGe(
            address(escrow).balance,
            escrow.totalLocked(escrow.NATIVE()) + escrow.totalClaimable(escrow.NATIVE()),
            "native liabilities exceed the balance"
        );
    }

    function invariant_SolventInToken() public view {
        assertGe(
            usdt.balanceOf(address(escrow)),
            escrow.totalLocked(address(usdt)) + escrow.totalClaimable(address(usdt)),
            "token liabilities exceed the balance"
        );
    }

    /// Every unit funded is either still escrowed or has been settled. None appear, none vanish.
    function invariant_NativeIsConserved() public view {
        assertEq(
            handler.ghostFundedNative(),
            escrow.totalLocked(escrow.NATIVE()) + handler.ghostSettledNative(),
            "native funded does not equal locked plus settled"
        );
    }

    function invariant_TokenIsConserved() public view {
        assertEq(
            handler.ghostFundedToken(),
            escrow.totalLocked(address(usdt)) + handler.ghostSettledToken(),
            "token funded does not equal locked plus settled"
        );
    }

    /// The owner holds config power only: no sequence of admin calls pays it anything.
    function invariant_OwnerNeverReceivesFunds() public view {
        assertEq(owner.balance, 0, "owner received native funds");
        assertEq(usdt.balanceOf(owner), 0, "owner received tokens");
    }

    /// Deals are terminal: the open list never holds one the contract has settled.
    function invariant_OpenDealsAreActuallyOpen() public view {
        uint256 count = handler.openDealCount();
        for (uint256 i; i < count; ++i) {
            (,,,,,,, TetheraEscrow.State state) = escrow.deals(handler.openDeals(i));
            assertTrue(state == TetheraEscrow.State.Locked, "a settled deal is still listed as open");
        }
    }

    function afterInvariant() public view {
        console.log("deals opened   ", handler.dealCounter());
        console.log("released       ", handler.ghostReleases());
        console.log("refunded       ", handler.ghostRefunds());
        console.log("still open     ", handler.openDealCount());
        console.log("native funded  ", handler.ghostFundedNative());
        console.log("token funded   ", handler.ghostFundedToken());
    }

    function _buildSigners() private {
        (address a, uint256 ka) = makeAddrAndKey("signer-a");
        (address b, uint256 kb) = makeAddrAndKey("signer-b");
        (address c, uint256 kc) = makeAddrAndKey("signer-c");

        signerAddresses = [a, b, c];
        signerKeys = [ka, kb, kc];

        for (uint256 i = 1; i < 3; ++i) {
            for (uint256 j = i; j > 0 && signerAddresses[j - 1] > signerAddresses[j]; --j) {
                (signerAddresses[j - 1], signerAddresses[j]) = (signerAddresses[j], signerAddresses[j - 1]);
                (signerKeys[j - 1], signerKeys[j]) = (signerKeys[j], signerKeys[j - 1]);
            }
        }
    }
}
