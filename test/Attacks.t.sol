// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TetheraEscrow} from "../src/TetheraEscrow.sol";
import {EscrowTestBase} from "./EscrowTestBase.sol";
import {PickyReceiver, ReentrantPayee, RejectingReceiver} from "./mocks/Receivers.sol";
import {BlacklistToken} from "./mocks/Tokens.sol";

/// @notice The adversarial half: reentrancy, push-payment griefing, and a blacklisting token.
contract AttacksTest is EscrowTestBase {
    bytes32 internal constant VICTIM_DEAL = keccak256("victim");

    // ------------------------------------------------------- reentrancy

    function test_Release_ResistsCrossFunctionReentrancy() public {
        ReentrantPayee attacker = new ReentrantPayee(escrow);

        // A second deal, funded by someone else, is what the attacker is really after.
        uint64 shortDeadline = uint64(block.timestamp) + escrow.MIN_LOCK();
        vm.prank(seller);
        escrow.lockNative{value: 40 ether}(VICTIM_DEAL, buyer, seller, shortDeadline, FEE_BPS);

        _lockNative(DEAL, 10 ether, address(attacker), seller);
        attacker.arm(DEAL, VICTIM_DEAL);

        // The victim deal is now refundable, so the reentrant call would otherwise succeed.
        vm.warp(shortDeadline + 1);
        assertLt(block.timestamp, _dealDeadline(DEAL), "attacker's own deal must still be open");

        _release(DEAL);

        assertEq(attacker.reentryAttempts(), 1, "the attacker never tried");
        assertFalse(attacker.lastReentrySucceeded(), "reentrancy went through");
        assertTrue(_dealState(VICTIM_DEAL) == TetheraEscrow.State.Locked, "victim deal was touched");
        assertEq(address(escrow).balance, 40 ether, "escrow lost the other deal's funds");
        assertEq(address(attacker).balance, 9.9 ether, "attacker got more than its own deal");

        // And the victim deal still settles normally afterwards.
        vm.prank(stranger);
        escrow.refund(VICTIM_DEAL);
        assertEq(address(escrow).balance, 0);
    }

    // ------------------------------------------------ push-payment DoS

    function test_RejectingPayee_DoesNotBlockSettlement() public {
        RejectingReceiver griefer = new RejectingReceiver();
        address native = escrow.NATIVE();

        _lockNative(DEAL, 10 ether, address(griefer), seller);
        _lockNative(OTHER_DEAL, 5 ether, buyer, seller);

        _release(DEAL);

        assertTrue(_dealState(DEAL) == TetheraEscrow.State.Released, "a griefer stalled the deal");
        assertEq(escrow.claimable(native, address(griefer)), 9.9 ether, "payout not deferred");
        assertEq(escrow.totalClaimable(native), 9.9 ether);
        assertEq(feeCollector.balance, 0.1 ether, "fee blocked by the griefer");

        // Everyone else is unaffected.
        _release(OTHER_DEAL);
        assertEq(buyer.balance, 4.95 ether);
        assertEq(address(escrow).balance, 9.9 ether, "only the deferred payout should remain");
    }

    function test_RejectingReceiver_OnlyGriefsItself() public {
        RejectingReceiver griefer = new RejectingReceiver();
        address native = escrow.NATIVE();

        _lockNative(DEAL, 10 ether, address(griefer), seller);
        _release(DEAL);

        vm.prank(address(griefer));
        vm.expectRevert(TetheraEscrow.TransferFailed.selector);
        escrow.claim(native);

        assertEq(escrow.claimable(native, address(griefer)), 9.9 ether, "claim consumed on failure");
    }

    function test_DeferredPayout_CanBePulledOnceTheReceiverRelents() public {
        PickyReceiver picky = new PickyReceiver();
        address native = escrow.NATIVE();

        _lockNative(DEAL, 10 ether, address(picky), seller);
        _release(DEAL);
        assertEq(escrow.claimable(native, address(picky)), 9.9 ether);

        picky.setAccepting(true);
        assertEq(picky.claimFrom(escrow, native), 9.9 ether);

        assertEq(address(picky).balance, 9.9 ether);
        assertEq(escrow.claimable(native, address(picky)), 0);
        assertEq(escrow.totalClaimable(native), 0);
        assertEq(address(escrow).balance, 0, "escrow kept dust");
    }

    function test_RejectingFeeCollector_DoesNotBlockThePayee() public {
        RejectingReceiver griefer = new RejectingReceiver();
        vm.prank(owner);
        escrow.setFeeCollector(address(griefer));

        _lockNative(DEAL, 10 ether);
        _release(DEAL);

        assertEq(buyer.balance, 9.9 ether, "payee held hostage by the fee collector");
        assertEq(escrow.claimable(escrow.NATIVE(), address(griefer)), 0.1 ether);
    }

    function test_RevertWhen_ClaimingNothing() public {
        address native = escrow.NATIVE();

        vm.prank(stranger);
        vm.expectRevert(TetheraEscrow.NothingToClaim.selector);
        escrow.claim(native);
    }

    // ------------------------------------------------ blacklisting token

    function test_BlacklistedPayee_DoesNotFreezeTheDeal() public {
        BlacklistToken token = new BlacklistToken();
        token.mint(seller, 1_000e6);

        vm.startPrank(seller);
        token.approve(address(escrow), 1_000e6);
        escrow.lockToken(
            DEAL, address(token), 1_000e6, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS
        );
        vm.stopPrank();

        token.block_(buyer);
        _release(DEAL);

        assertTrue(_dealState(DEAL) == TetheraEscrow.State.Released);
        assertEq(escrow.claimable(address(token), buyer), 990e6, "payout not deferred");
        assertEq(token.balanceOf(feeCollector), 10e6, "fee blocked by an unrelated blacklisting");

        // The escrow keeps holding exactly what it owes; a claim while still blocked reverts
        // and leaves the entitlement intact, so nothing is burnt by trying.
        assertEq(token.balanceOf(address(escrow)), 990e6);

        vm.prank(buyer);
        vm.expectRevert(TetheraEscrow.TransferFailed.selector);
        escrow.claim(address(token));

        assertEq(escrow.claimable(address(token), buyer), 990e6, "entitlement lost on a failed claim");
    }
}
