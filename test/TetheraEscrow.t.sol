// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TetheraEscrow} from "../src/TetheraEscrow.sol";
import {EscrowTestBase} from "./EscrowTestBase.sol";
import {FeeOnTransferToken, MockERC20} from "./mocks/Tokens.sol";

contract TetheraEscrowTest is EscrowTestBase {
    /// @dev secp256k1 group order, for building the malleable twin of a valid signature.
    uint256 private constant CURVE_ORDER = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    event DealLocked(
        bytes32 indexed dealId,
        address indexed token,
        address indexed funder,
        address payee,
        address refundTo,
        uint256 amount,
        uint64 deadline,
        uint16 feeBps
    );
    event DealReleased(bytes32 indexed dealId, address indexed payee, uint256 payout, uint256 fee);
    event DealRefunded(bytes32 indexed dealId, address indexed refundTo, uint256 amount);
    event DeadlineExtended(bytes32 indexed dealId, uint64 previousDeadline, uint64 newDeadline);

    // ------------------------------------------------------------ locking

    function test_LockNative_HoldsTheFundsAndRecordsTheDeal() public {
        uint64 deadline = _lockNative(DEAL, 10 ether);

        assertEq(address(escrow).balance, 10 ether, "escrow did not receive the TRX");
        assertEq(escrow.totalLocked(escrow.NATIVE()), 10 ether, "locked total not tracked");
        assertEq(_dealAmount(DEAL), 10 ether, "deal amount wrong");
        assertEq(_dealDeadline(DEAL), deadline, "deadline not stored");
        assertTrue(_dealState(DEAL) == TetheraEscrow.State.Locked, "deal not locked");
    }

    function test_LockNative_EmitsDealLocked() public {
        uint64 deadline = uint64(block.timestamp) + LOCK_WINDOW;

        vm.expectEmit(true, true, true, true, address(escrow));
        emit DealLocked(DEAL, escrow.NATIVE(), seller, buyer, seller, 10 ether, deadline, FEE_BPS);

        vm.prank(seller);
        escrow.lockNative{value: 10 ether}(DEAL, buyer, seller, deadline, FEE_BPS);
    }

    function test_LockToken_WorksWithATokenThatReturnsNothing() public {
        _lockUsdt(DEAL, 1_000e6);

        assertEq(usdt.balanceOf(address(escrow)), 1_000e6, "USDT-shaped transferFrom not accepted");
        assertEq(_dealAmount(DEAL), 1_000e6);
    }

    function test_LockToken_RecordsWhatActuallyArrived() public {
        FeeOnTransferToken token = new FeeOnTransferToken();
        token.mint(seller, 1_000e6);

        vm.startPrank(seller);
        token.approve(address(escrow), 1_000e6);
        escrow.lockToken(
            DEAL, address(token), 1_000e6, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS
        );
        vm.stopPrank();

        // 1% stayed with the token, so the escrow promises 990, not 1000.
        assertEq(_dealAmount(DEAL), 990e6, "escrow promised more than it holds");
        assertEq(token.balanceOf(address(escrow)), 990e6);
        assertEq(escrow.totalLocked(address(token)), 990e6);
    }

    // --------------------------------------------------------- settlement

    function test_Release_PaysThePayeeAndTheFeeCollector() public {
        _lockNative(DEAL, 10 ether);

        _release(DEAL);

        assertEq(buyer.balance, 9.9 ether, "payee underpaid");
        assertEq(feeCollector.balance, 0.1 ether, "fee not collected");
        assertEq(address(escrow).balance, 0, "escrow kept something");
        assertEq(escrow.totalLocked(escrow.NATIVE()), 0);
        assertTrue(_dealState(DEAL) == TetheraEscrow.State.Released);
    }

    function test_Release_PaysUsdt() public {
        _lockUsdt(DEAL, 1_000e6);

        _release(DEAL);

        assertEq(usdt.balanceOf(buyer), 990e6);
        assertEq(usdt.balanceOf(feeCollector), 10e6);
        assertEq(usdt.balanceOf(address(escrow)), 0);
    }

    function test_Release_EmitsDealReleased() public {
        _lockNative(DEAL, 10 ether);

        vm.expectEmit(true, true, false, true, address(escrow));
        emit DealReleased(DEAL, buyer, 9.9 ether, 0.1 ether);

        _release(DEAL);
    }

    function test_Release_AcceptsMoreSignaturesThanTheThreshold() public {
        _lockNative(DEAL, 10 ether);

        _release(DEAL, 3);

        assertEq(buyer.balance, 9.9 ether);
    }

    function test_Refund_AfterTheDeadline_NeedsNoKeyAtAll() public {
        uint64 deadline = _lockNative(DEAL, 10 ether);
        vm.warp(deadline);

        vm.expectEmit(true, true, false, true, address(escrow));
        emit DealRefunded(DEAL, seller, 10 ether);

        // A complete stranger: this is the path that survives the operator.
        vm.prank(stranger);
        escrow.refund(DEAL);

        assertEq(seller.balance, 1_000 ether, "seller not made whole");
        assertEq(address(escrow).balance, 0);
        assertTrue(_dealState(DEAL) == TetheraEscrow.State.Refunded);
    }

    function test_RefundEarly_ReturnsEverythingWithoutAFee() public {
        _lockNative(DEAL, 10 ether);

        _refundEarly(DEAL);

        assertEq(seller.balance, 1_000 ether, "a refund must not be charged a fee");
        assertEq(feeCollector.balance, 0);
    }

    function test_ExtendDeadline_PushesTheExitOut() public {
        uint64 deadline = _lockNative(DEAL, 10 ether);
        uint64 extended = deadline + 3 days;
        uint256 expiry = _expiry();

        vm.expectEmit(true, false, false, true, address(escrow));
        emit DeadlineExtended(DEAL, deadline, extended);

        vm.prank(relayer);
        escrow.extendDeadline(DEAL, extended, expiry, _quorum(escrow.extendDigest(DEAL, extended, expiry), 2));

        assertEq(_dealDeadline(DEAL), extended);

        vm.warp(deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.DeadlineNotReached.selector, DEAL, extended));
        escrow.refund(DEAL);
    }

    // --------------------------------------------- signatures and quorum

    function test_RevertWhen_QuorumNotMet() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes[] memory one = _quorum(escrow.releaseDigest(DEAL, expiry), 1);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.QuorumNotMet.selector, 1, THRESHOLD));
        escrow.release(DEAL, expiry, one);
    }

    function test_RevertWhen_TheSameSignerSignsTwice() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes32 digest = escrow.releaseDigest(DEAL, expiry);

        bytes[] memory duplicated = new bytes[](2);
        duplicated[0] = _sign(signerKeys[0], digest);
        duplicated[1] = _sign(signerKeys[0], digest);

        vm.prank(relayer);
        vm.expectRevert(TetheraEscrow.SignersNotSorted.selector);
        escrow.release(DEAL, expiry, duplicated);
    }

    function test_RevertWhen_SignaturesAreOutOfOrder() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes32 digest = escrow.releaseDigest(DEAL, expiry);

        bytes[] memory reversed = new bytes[](2);
        reversed[0] = _sign(signerKeys[1], digest);
        reversed[1] = _sign(signerKeys[0], digest);

        vm.prank(relayer);
        vm.expectRevert(TetheraEscrow.SignersNotSorted.selector);
        escrow.release(DEAL, expiry, reversed);
    }

    function test_RevertWhen_ASignerIsNotOnTheList() public {
        _lockNative(DEAL, 10 ether);
        (address mallory, uint256 malloryKey) = makeAddrAndKey("mallory");
        uint256 expiry = _expiry();
        bytes32 digest = escrow.releaseDigest(DEAL, expiry);

        bytes[] memory signatures = new bytes[](2);
        // Keep the ascending order the contract wants, so this fails on membership only.
        (signatures[0], signatures[1]) = mallory < signerAddresses[2]
            ? (_sign(malloryKey, digest), _sign(signerKeys[2], digest))
            : (_sign(signerKeys[2], digest), _sign(malloryKey, digest));

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotASigner.selector, mallory));
        escrow.release(DEAL, expiry, signatures);
    }

    function test_RevertWhen_SignaturesHaveExpired() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes[] memory signatures = _quorum(escrow.releaseDigest(DEAL, expiry), THRESHOLD);

        vm.warp(expiry + 1);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.SignatureExpired.selector, expiry));
        escrow.release(DEAL, expiry, signatures);
    }

    function test_RevertWhen_SignaturesBelongToAnotherDeal() public {
        _lockNative(DEAL, 10 ether);
        _lockNative(OTHER_DEAL, 1 ether);
        uint256 expiry = _expiry();

        bytes[] memory forOtherDeal = _quorum(escrow.releaseDigest(OTHER_DEAL, expiry), THRESHOLD);

        // The digest binds the deal, so these recover to two unrelated addresses.
        vm.prank(relayer);
        vm.expectRevert();
        escrow.release(DEAL, expiry, forOtherDeal);
    }

    function test_RevertWhen_ASignatureIsMalleable() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes32 digest = escrow.releaseDigest(DEAL, expiry);

        bytes[] memory signatures = new bytes[](2);
        signatures[0] = _flip(signerKeys[0], digest);
        signatures[1] = _sign(signerKeys[1], digest);

        vm.prank(relayer);
        vm.expectRevert(TetheraEscrow.MalleableSignature.selector);
        escrow.release(DEAL, expiry, signatures);
    }

    function test_RevertWhen_ASignatureIsTheWrongLength() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();

        bytes[] memory signatures = new bytes[](2);
        signatures[0] = hex"deadbeef";
        signatures[1] = _sign(signerKeys[1], escrow.releaseDigest(DEAL, expiry));

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.BadSignatureLength.selector, 4));
        escrow.release(DEAL, expiry, signatures);
    }

    function test_SignerRotation_InvalidatesTheOldSigners() public {
        _lockNative(DEAL, 10 ether);
        uint256 expiry = _expiry();
        bytes[] memory oldSignatures = _quorum(escrow.releaseDigest(DEAL, expiry), THRESHOLD);

        address[] memory replacement = new address[](1);
        replacement[0] = makeAddr("fresh-signer");
        vm.prank(owner);
        escrow.setSigners(replacement, 1);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotASigner.selector, signerAddresses[0]));
        escrow.release(DEAL, expiry, oldSignatures);
    }

    // ------------------------------------------------ lifecycle and time

    function test_RevertWhen_ReleasingAfterTheDeadline() public {
        uint64 deadline = _lockNative(DEAL, 10 ether);
        uint256 expiry = deadline + 1 hours;
        bytes[] memory signatures = _quorum(escrow.releaseDigest(DEAL, expiry), THRESHOLD);

        vm.warp(deadline);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.DeadlinePassed.selector, DEAL));
        escrow.release(DEAL, expiry, signatures);
    }

    function test_RevertWhen_RefundingBeforeTheDeadline() public {
        uint64 deadline = _lockNative(DEAL, 10 ether);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.DeadlineNotReached.selector, DEAL, deadline));
        escrow.refund(DEAL);
    }

    function test_RevertWhen_ReleasingTwice() public {
        _lockNative(DEAL, 10 ether);
        _release(DEAL);

        uint256 expiry = _expiry();
        bytes[] memory signatures = _quorum(escrow.releaseDigest(DEAL, expiry), THRESHOLD);

        vm.prank(relayer);
        vm.expectRevert(
            abi.encodeWithSelector(TetheraEscrow.DealNotLocked.selector, DEAL, TetheraEscrow.State.Released)
        );
        escrow.release(DEAL, expiry, signatures);
    }

    function test_RevertWhen_TheDealIdIsReused() public {
        _lockNative(DEAL, 10 ether);

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.DealExists.selector, DEAL));
        escrow.lockNative{value: 1 ether}(DEAL, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS);
    }

    function test_RevertWhen_LockingNothing() public {
        vm.prank(seller);
        vm.expectRevert(TetheraEscrow.ZeroAmount.selector);
        escrow.lockNative{value: 0}(DEAL, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS);
    }

    function test_RevertWhen_TheFeeIsAboveTheCap() public {
        uint16 tooMuch = escrow.MAX_FEE_BPS() + 1;

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.FeeTooHigh.selector, tooMuch));
        escrow.lockNative{value: 1 ether}(DEAL, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, tooMuch);
    }

    function test_RevertWhen_TheDeadlineIsOutOfBounds() public {
        uint64 tooSoon = uint64(block.timestamp) + 1 minutes;
        uint64 tooFar = uint64(block.timestamp) + 31 days;

        vm.startPrank(seller);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.BadDeadline.selector, tooSoon));
        escrow.lockNative{value: 1 ether}(DEAL, buyer, seller, tooSoon, FEE_BPS);

        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.BadDeadline.selector, tooFar));
        escrow.lockNative{value: 1 ether}(DEAL, buyer, seller, tooFar, FEE_BPS);
        vm.stopPrank();
    }

    function test_RevertWhen_ExtendingBeyondTheHardCap() public {
        _lockNative(DEAL, 10 ether);
        uint64 tooFar = uint64(block.timestamp) + escrow.MAX_TOTAL_LOCK() + 1;
        uint256 expiry = _expiry();
        // Built up front: `vm.expectRevert` binds to the next call, and `extendDigest` is one.
        bytes[] memory signatures = _quorum(escrow.extendDigest(DEAL, tooFar, expiry), 2);

        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.BadDeadline.selector, tooFar));
        escrow.extendDeadline(DEAL, tooFar, expiry, signatures);
    }

    // -------------------------------------------------------------- admin

    function test_OnlyOwnerFunctions_RevertForStrangers() public {
        address[3] memory strangers = [stranger, buyer, signerAddresses[0]];
        address[] memory list = new address[](1);
        list[0] = makeAddr("whoever");
        address native = escrow.NATIVE();

        for (uint256 i; i < strangers.length; ++i) {
            vm.startPrank(strangers[i]);
            vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotOwner.selector, strangers[i]));
            escrow.setSigners(list, 1);

            vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotOwner.selector, strangers[i]));
            escrow.setFeeCollector(strangers[i]);

            vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotOwner.selector, strangers[i]));
            escrow.transferOwnership(strangers[i]);

            vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotOwner.selector, strangers[i]));
            escrow.sweepUnaccounted(native, strangers[i]);
            vm.stopPrank();
        }
    }

    function test_OwnerCannotReachEscrowedFunds() public {
        _lockNative(DEAL, 10 ether);
        _lockUsdt(OTHER_DEAL, 1_000e6);
        address native = escrow.NATIVE();

        vm.startPrank(owner);
        vm.expectRevert(TetheraEscrow.NothingToSweep.selector);
        escrow.sweepUnaccounted(native, owner);

        vm.expectRevert(TetheraEscrow.NothingToSweep.selector);
        escrow.sweepUnaccounted(address(usdt), owner);
        vm.stopPrank();

        assertEq(address(escrow).balance, 10 ether, "escrowed TRX moved");
        assertEq(usdt.balanceOf(address(escrow)), 1_000e6, "escrowed USDT moved");
    }

    function test_SweepUnaccounted_MovesOnlyStrayFunds() public {
        _lockUsdt(DEAL, 1_000e6);
        usdt.mint(address(escrow), 7e6); // someone transferred straight to the contract
        vm.deal(address(escrow), 3 ether); // and TRX arrived without a deal

        vm.startPrank(owner);
        assertEq(escrow.sweepUnaccounted(address(usdt), owner), 7e6);
        assertEq(escrow.sweepUnaccounted(escrow.NATIVE(), owner), 3 ether);
        vm.stopPrank();

        assertEq(usdt.balanceOf(address(escrow)), 1_000e6, "sweep took escrowed USDT");
        assertEq(address(escrow).balance, 0);

        // The deal still settles in full afterwards.
        _release(DEAL);
        assertEq(usdt.balanceOf(buyer), 990e6);
    }

    function test_OwnershipTransfer_IsTwoStep() public {
        address next = makeAddr("next-owner");

        vm.prank(owner);
        escrow.transferOwnership(next);
        assertEq(escrow.owner(), owner, "ownership moved too early");

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotPendingOwner.selector, stranger));
        escrow.acceptOwnership();

        vm.prank(next);
        escrow.acceptOwnership();
        assertEq(escrow.owner(), next);
        assertEq(escrow.pendingOwner(), address(0));
    }

    function test_RevertWhen_TheSignerSetIsUnusable() public {
        address[] memory two = new address[](2);
        two[0] = signerAddresses[0];
        two[1] = signerAddresses[1];

        vm.startPrank(owner);
        vm.expectRevert(TetheraEscrow.BadSignerSet.selector);
        escrow.setSigners(two, 3); // threshold above the set size

        vm.expectRevert(TetheraEscrow.BadSignerSet.selector);
        escrow.setSigners(new address[](0), 1);

        address[] memory unsorted = new address[](2);
        unsorted[0] = signerAddresses[1];
        unsorted[1] = signerAddresses[0];
        vm.expectRevert(TetheraEscrow.SignersNotSorted.selector);
        escrow.setSigners(unsorted, 1);
        vm.stopPrank();
    }

    function test_RevertWhen_LockingANonContractAsAToken() public {
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(TetheraEscrow.NotAContract.selector, stranger));
        escrow.lockToken(DEAL, stranger, 1e6, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS);
    }

    function test_RevertWhen_TheTokenTransferFails() public {
        MockERC20 token = new MockERC20();
        token.mint(seller, 1e6); // minted, but never approved

        vm.prank(seller);
        vm.expectRevert(TetheraEscrow.TransferFailed.selector);
        escrow.lockToken(
            DEAL, address(token), 1e6, buyer, seller, uint64(block.timestamp) + LOCK_WINDOW, FEE_BPS
        );
    }

    // ---------------------------------------------------------- helpers

    /// @dev The other valid encoding of the same signature: (r, n - s, v flipped).
    function _flip(uint256 key, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, bytes32(CURVE_ORDER - uint256(s)), v == 27 ? uint8(28) : uint8(27));
    }
}
