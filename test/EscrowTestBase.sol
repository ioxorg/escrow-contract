// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

import {TetheraEscrow} from "../src/TetheraEscrow.sol";
import {MockUSDT} from "./mocks/Tokens.sol";

/// @notice Shared rig: a 2-of-3 escrow, a Tether-shaped token, and signing helpers.
abstract contract EscrowTestBase is Test {
    TetheraEscrow internal escrow;
    MockUSDT internal usdt;

    address internal owner = makeAddr("owner");
    address internal feeCollector = makeAddr("feeCollector");
    address internal seller = makeAddr("seller");
    address internal buyer = makeAddr("buyer");
    address internal relayer = makeAddr("relayer");
    address internal stranger = makeAddr("stranger");

    /// @dev Ascending by address, which is the order `release` demands.
    address[3] internal signerAddresses;
    uint256[3] internal signerKeys;

    uint256 internal constant THRESHOLD = 2;
    uint64 internal constant LOCK_WINDOW = 2 days;
    uint16 internal constant FEE_BPS = 100; // 1%
    uint256 internal constant SIG_TTL = 1 hours;

    bytes32 internal constant DEAL = keccak256("trade-1");
    bytes32 internal constant OTHER_DEAL = keccak256("trade-2");

    function setUp() public virtual {
        vm.warp(1_760_000_000);
        _buildSigners();

        address[] memory list = new address[](3);
        for (uint256 i; i < 3; ++i) {
            list[i] = signerAddresses[i];
        }

        escrow = new TetheraEscrow(owner, feeCollector, list, THRESHOLD);
        usdt = new MockUSDT();

        vm.deal(seller, 1_000 ether);
        vm.deal(relayer, 1 ether);
        vm.label(address(escrow), "escrow");
        vm.label(address(usdt), "usdt");
    }

    // ----------------------------------------------------------- signing

    function _buildSigners() private {
        (address a, uint256 ka) = makeAddrAndKey("signer-a");
        (address b, uint256 kb) = makeAddrAndKey("signer-b");
        (address c, uint256 kc) = makeAddrAndKey("signer-c");

        signerAddresses = [a, b, c];
        signerKeys = [ka, kb, kc];

        // Insertion sort: the contract requires strictly ascending signer order.
        for (uint256 i = 1; i < 3; ++i) {
            for (uint256 j = i; j > 0 && signerAddresses[j - 1] > signerAddresses[j]; --j) {
                (signerAddresses[j - 1], signerAddresses[j]) = (signerAddresses[j], signerAddresses[j - 1]);
                (signerKeys[j - 1], signerKeys[j]) = (signerKeys[j], signerKeys[j - 1]);
            }
        }
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @notice The first `count` signers, in the ascending order the contract checks.
    function _quorum(bytes32 digest, uint256 count) internal view returns (bytes[] memory signatures) {
        signatures = new bytes[](count);
        for (uint256 i; i < count; ++i) {
            signatures[i] = _sign(signerKeys[i], digest);
        }
    }

    function _expiry() internal view returns (uint256) {
        return block.timestamp + SIG_TTL;
    }

    // ------------------------------------------------------------- deals

    function _lockNative(bytes32 dealId, uint256 amount) internal returns (uint64 deadline) {
        return _lockNative(dealId, amount, buyer, seller);
    }

    function _lockNative(bytes32 dealId, uint256 amount, address payee, address refundTo)
        internal
        returns (uint64 deadline)
    {
        deadline = uint64(block.timestamp) + LOCK_WINDOW;
        vm.prank(seller);
        escrow.lockNative{value: amount}(dealId, payee, refundTo, deadline, FEE_BPS);
    }

    function _lockUsdt(bytes32 dealId, uint256 amount) internal returns (uint64 deadline) {
        return _lockUsdt(dealId, amount, buyer, seller);
    }

    function _lockUsdt(bytes32 dealId, uint256 amount, address payee, address refundTo)
        internal
        returns (uint64 deadline)
    {
        usdt.mint(seller, amount);
        deadline = uint64(block.timestamp) + LOCK_WINDOW;

        vm.startPrank(seller);
        usdt.approve(address(escrow), amount);
        escrow.lockToken(dealId, address(usdt), amount, payee, refundTo, deadline, FEE_BPS);
        vm.stopPrank();
    }

    function _release(bytes32 dealId) internal {
        _release(dealId, THRESHOLD);
    }

    function _release(bytes32 dealId, uint256 signatureCount) internal {
        uint256 expiry = _expiry();
        bytes[] memory signatures = _quorum(escrow.releaseDigest(dealId, expiry), signatureCount);
        vm.prank(relayer);
        escrow.release(dealId, expiry, signatures);
    }

    function _refundEarly(bytes32 dealId) internal {
        uint256 expiry = _expiry();
        bytes[] memory signatures = _quorum(escrow.refundDigest(dealId, expiry), THRESHOLD);
        vm.prank(relayer);
        escrow.refundEarly(dealId, expiry, signatures);
    }

    function _dealState(bytes32 dealId) internal view returns (TetheraEscrow.State state) {
        (,,,,,,, state) = escrow.deals(dealId);
    }

    function _dealAmount(bytes32 dealId) internal view returns (uint256 amount) {
        (,,, uint128 stored,,,,) = escrow.deals(dealId);
        amount = stored;
    }

    function _dealDeadline(bytes32 dealId) internal view returns (uint64 deadline) {
        (,,,, deadline,,,) = escrow.deals(dealId);
    }
}
