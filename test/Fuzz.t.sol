// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TetheraEscrow} from "../src/TetheraEscrow.sol";
import {EscrowTestBase} from "./EscrowTestBase.sol";

contract FuzzTest is EscrowTestBase {
    function testFuzz_LockThenRefund_IsLossless(uint256 amount, uint64 window) public {
        amount = bound(amount, 1, 500 ether);
        window = uint64(bound(window, escrow.MIN_LOCK(), escrow.MAX_LOCK()));

        uint64 deadline = uint64(block.timestamp) + window;
        uint256 before = seller.balance;

        vm.prank(seller);
        escrow.lockNative{value: amount}(DEAL, buyer, seller, deadline, FEE_BPS);

        vm.warp(deadline);
        vm.prank(stranger);
        escrow.refund(DEAL);

        assertEq(seller.balance, before, "value leaked in a lock/refund round trip");
        assertEq(address(escrow).balance, 0, "escrow kept dust");
        assertEq(escrow.totalLocked(escrow.NATIVE()), 0);
    }

    function testFuzz_Release_ConservesEveryUnit(uint256 amount, uint16 feeBps) public {
        amount = bound(amount, 1, 500 ether);
        feeBps = uint16(bound(feeBps, 0, escrow.MAX_FEE_BPS()));

        vm.prank(seller);
        escrow.lockNative{value: amount}(DEAL, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, feeBps);

        _release(DEAL);

        assertEq(buyer.balance + feeCollector.balance, amount, "value created or destroyed");
        assertLe(feeCollector.balance, (amount * escrow.MAX_FEE_BPS()) / escrow.BPS(), "fee above cap");
        assertEq(address(escrow).balance, 0, "escrow kept dust");
    }

    function testFuzz_Release_NeedsTheFullQuorum(uint8 signatureCount) public {
        uint256 count = bound(signatureCount, 0, THRESHOLD - 1);
        _lockNative(DEAL, 10 ether);

        uint256 expiry = _expiry();
        bytes[] memory signatures = _quorum(escrow.releaseDigest(DEAL, expiry), count);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.QuorumNotMet.selector, count, THRESHOLD));
        escrow.release(DEAL, expiry, signatures);
    }

    function testFuzz_Refund_IsNeverPossibleEarly(uint64 elapsed) public {
        uint64 deadline = _lockNative(DEAL, 10 ether);
        elapsed = uint64(bound(elapsed, 0, LOCK_WINDOW - 1));

        vm.warp(block.timestamp + elapsed);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.DeadlineNotReached.selector, DEAL, deadline));
        escrow.refund(DEAL);
    }

    function testFuzz_AnyFunderCanLock_ButOnlyTheDealDecidesWhereItGoes(address funder, uint256 amount)
        public
    {
        vm.assume(funder != address(0) && funder.code.length == 0);
        vm.assume(funder != buyer && funder != seller && funder != feeCollector);
        amount = bound(amount, 1, 100 ether);
        vm.deal(funder, amount);

        vm.prank(funder);
        escrow.lockNative{value: amount}(DEAL, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS);

        _release(DEAL);

        assertEq(funder.balance, 0, "the funder got something back");
        assertEq(buyer.balance + feeCollector.balance, amount, "funds went somewhere else");
    }
}
