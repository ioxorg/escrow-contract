// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

import {TetheraEscrow} from "../../src/TetheraEscrow.sol";
import {RejectingReceiver} from "../mocks/Receivers.sol";
import {MockUSDT} from "../mocks/Tokens.sol";

/// @notice Bounds and shapes what the fuzzer does to the escrow.
/// @dev Every entry point returns early instead of reverting, so `fail_on_revert = true` means
///      what it should: a revert is a bug in the contract or in this handler, never noise.
contract EscrowHandler is Test {
    TetheraEscrow public immutable escrow;
    MockUSDT public immutable usdt;
    address public immutable dumpster;

    address[4] public actors;
    address[3] public payees;
    address[3] internal signerAddresses;
    uint256[3] internal signerKeys;

    bytes32[] public openDeals;
    uint256 public dealCounter;

    // Ghosts: what the handler believes it put in and took out, per asset.
    uint256 public ghostFundedNative;
    uint256 public ghostSettledNative;
    uint256 public ghostFundedToken;
    uint256 public ghostSettledToken;
    uint256 public ghostReleases;
    uint256 public ghostRefunds;
    uint256 public ghostDeferrals;

    constructor(
        TetheraEscrow escrow_,
        MockUSDT usdt_,
        address[3] memory signerAddresses_,
        uint256[3] memory signerKeys_
    ) {
        escrow = escrow_;
        usdt = usdt_;
        signerAddresses = signerAddresses_;
        signerKeys = signerKeys_;
        dumpster = makeAddr("dumpster");

        for (uint256 i; i < 4; ++i) {
            address actor = makeAddr(string.concat("actor", vm.toString(i)));
            actors[i] = actor;
            vm.deal(actor, 10_000 ether);
            usdt.mint(actor, 10_000_000e6);
        }

        payees[0] = makeAddr("payee-eoa-1");
        payees[1] = makeAddr("payee-eoa-2");
        // A payee that refuses payment: the deferred-payout path must stay solvent too.
        payees[2] = address(new RejectingReceiver());
    }

    // ------------------------------------------------------------ actions

    function lockNative(uint256 actorSeed, uint256 payeeSeed, uint256 amount, uint256 window) external {
        address actor = actors[bound(actorSeed, 0, 3)];
        amount = bound(amount, 1, actor.balance / 4);
        if (amount == 0) return;
        uint64 deadline = _deadline(window);

        bytes32 dealId = _nextDealId();
        vm.prank(actor);
        escrow.lockNative{value: amount}(dealId, payees[bound(payeeSeed, 0, 2)], actor, deadline, 100);

        openDeals.push(dealId);
        ghostFundedNative += amount;
    }

    function lockToken(uint256 actorSeed, uint256 payeeSeed, uint256 amount, uint256 window) external {
        address actor = actors[bound(actorSeed, 0, 3)];
        amount = bound(amount, 1, usdt.balanceOf(actor) / 4);
        if (amount == 0) return;
        uint64 deadline = _deadline(window);

        bytes32 dealId = _nextDealId();
        vm.startPrank(actor);
        usdt.approve(address(escrow), amount);
        escrow.lockToken(dealId, address(usdt), amount, payees[bound(payeeSeed, 0, 2)], actor, deadline, 100);
        vm.stopPrank();

        openDeals.push(dealId);
        ghostFundedToken += amount;
    }

    function release(uint256 dealSeed) external {
        (bool found, uint256 index, bytes32 dealId) = _pickOpenDeal(dealSeed);
        if (!found) return;

        (address token,,, uint128 amount, uint64 deadline,,,) = escrow.deals(dealId);
        if (block.timestamp >= deadline) return;

        uint256 expiry = block.timestamp + 1 hours;
        vm.prank(actors[0]);
        escrow.release(dealId, expiry, _quorum(escrow.releaseDigest(dealId, expiry)));

        _settle(index, token, amount);
        ++ghostReleases;
    }

    function refund(uint256 dealSeed) external {
        (bool found, uint256 index, bytes32 dealId) = _pickOpenDeal(dealSeed);
        if (!found) return;

        (address token,,, uint128 amount, uint64 deadline,,,) = escrow.deals(dealId);
        if (block.timestamp < deadline) return;

        // Deliberately from an address with no role at all: this path needs no key.
        vm.prank(dumpster);
        escrow.refund(dealId);

        _settle(index, token, amount);
        ++ghostRefunds;
    }

    function refundEarly(uint256 dealSeed) external {
        (bool found, uint256 index, bytes32 dealId) = _pickOpenDeal(dealSeed);
        if (!found) return;

        (address token,,, uint128 amount,,,,) = escrow.deals(dealId);
        uint256 expiry = block.timestamp + 1 hours;

        vm.prank(actors[0]);
        escrow.refundEarly(dealId, expiry, _quorum(escrow.refundDigest(dealId, expiry)));

        _settle(index, token, amount);
        ++ghostRefunds;
    }

    function extend(uint256 dealSeed, uint256 extra) external {
        (bool found,, bytes32 dealId) = _pickOpenDeal(dealSeed);
        if (!found) return;

        (,,,, uint64 deadline, uint64 createdAt,,) = escrow.deals(dealId);
        uint64 cap = createdAt + escrow.MAX_TOTAL_LOCK();
        if (deadline >= cap) return;

        uint64 newDeadline = uint64(bound(extra, uint256(deadline) + 1, cap));
        uint256 expiry = block.timestamp + 1 hours;

        vm.prank(actors[0]);
        escrow.extendDeadline(
            dealId, newDeadline, expiry, _quorum(escrow.extendDigest(dealId, newDeadline, expiry))
        );
    }

    function claim(uint256 payeeSeed, bool native) external {
        address payee = payees[bound(payeeSeed, 0, 2)];
        address token = native ? escrow.NATIVE() : address(usdt);
        if (escrow.claimable(token, payee) == 0) return;
        if (payee == payees[2]) return; // it refuses payment; claiming would revert

        vm.prank(payee);
        escrow.claim(token);
    }

    /// @notice Rotate the threshold. Config power must never move money.
    function rotateThreshold(uint256 seed) external {
        address[] memory list = new address[](3);
        for (uint256 i; i < 3; ++i) {
            list[i] = signerAddresses[i];
        }
        vm.prank(escrow.owner());
        escrow.setSigners(list, bound(seed, 1, 3));
    }

    /// @notice Tokens arriving outside any deal must stay sweepable and never be counted as escrow.
    function donate(uint256 amount, bool native) external {
        amount = bound(amount, 1, 100 ether);
        if (native) {
            vm.deal(address(escrow), address(escrow).balance + amount);
        } else {
            usdt.mint(address(escrow), bound(amount, 1, 1_000e6));
        }
    }

    function sweep(bool native) external {
        address token = native ? escrow.NATIVE() : address(usdt);
        uint256 balance = native ? address(escrow).balance : usdt.balanceOf(address(escrow));
        if (balance <= escrow.totalLocked(token) + escrow.totalClaimable(token)) return;

        vm.prank(escrow.owner());
        escrow.sweepUnaccounted(token, dumpster);
    }

    function warp(uint256 delta) external {
        vm.warp(block.timestamp + bound(delta, 1 minutes, 5 days));
    }

    // ------------------------------------------------------------ helpers

    function openDealCount() external view returns (uint256) {
        return openDeals.length;
    }

    function _nextDealId() private returns (bytes32) {
        return keccak256(abi.encode("deal", ++dealCounter));
    }

    function _deadline(uint256 window) private view returns (uint64) {
        uint256 seconds_ = bound(window, escrow.MIN_LOCK(), escrow.MAX_LOCK());
        return uint64(block.timestamp + seconds_);
    }

    function _pickOpenDeal(uint256 seed) private view returns (bool found, uint256 index, bytes32 dealId) {
        if (openDeals.length == 0) return (false, 0, bytes32(0));
        index = bound(seed, 0, openDeals.length - 1);
        return (true, index, openDeals[index]);
    }

    function _settle(uint256 index, address token, uint256 amount) private {
        openDeals[index] = openDeals[openDeals.length - 1];
        openDeals.pop();

        if (token == escrow.NATIVE()) {
            ghostSettledNative += amount;
        } else {
            ghostSettledToken += amount;
        }
    }

    function _quorum(bytes32 digest) private view returns (bytes[] memory signatures) {
        uint256 count = escrow.threshold();
        signatures = new bytes[](count);
        for (uint256 i; i < count; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKeys[i], digest);
            signatures[i] = abi.encodePacked(r, s, v);
        }
    }
}
