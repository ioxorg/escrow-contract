// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

import {TetheraEscrow} from "../../src/TetheraEscrow.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";

/// @notice Deploys against real Nile state, when a node that supports it is available.
/// @dev Opt-in: set `TRON_JSONRPC_URL` to run it. Be warned that TronGrid's public JSON-RPC is
///      **not** enough. Foundry pins a fork to a block height and reads accounts at that height;
///      TronGrid answers every such call with
///
///          -32602: QUANTITY not supported, just support TAG as latest
///
///      so `vm.createSelectFork` fails in `setUp` against `https://nile.trongrid.io/jsonrpc`.
///      Running this suite needs a node that serves historical state over `eth_` methods.
///
///      What a fork could never prove anyway -- PUSH0 rejection, energy accounting, base58
///      addressing -- belongs in the Nile deployment checklist in README.md instead.
contract NileForkTest is Test {
    /// @dev Nile USDT, `TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf` in TRON's base58 form.
    IERC20 internal constant NILE_USDT = IERC20(0xECa9bC828A3005B9a3b909f2cc5c2a54794DE05F);

    TetheraEscrow internal escrow;
    address internal owner = makeAddr("owner");
    address internal feeCollector = makeAddr("feeCollector");
    address internal payee = makeAddr("payee");
    address internal seller = makeAddr("seller");

    bool internal offline;

    function setUp() public {
        string memory url = vm.envOr("TRON_JSONRPC_URL", string(""));
        if (bytes(url).length == 0) {
            offline = true;
            return;
        }
        vm.createSelectFork(url);

        address[] memory signers = new address[](1);
        signers[0] = makeAddr("only-signer");
        escrow = new TetheraEscrow(owner, feeCollector, signers, 1);
    }

    function test_RealUsdt_AnswersTheInterfaceWeCallItWith() public {
        vm.skip(offline);
        // A `balanceOf` that decodes is the whole point: it proves the ABI assumption holds
        // against the deployed Tether contract rather than against our mock of it.
        assertGe(NILE_USDT.balanceOf(address(this)), 0);
    }

    function test_LockAndRefund_OnRealChainState() public {
        vm.skip(offline);

        vm.deal(seller, 10 ether);
        uint64 deadline = uint64(block.timestamp) + 1 hours;

        vm.prank(seller);
        escrow.lockNative{value: 5 ether}(keccak256("fork-deal"), payee, seller, deadline, 100);
        assertEq(address(escrow).balance, 5 ether);

        vm.warp(deadline);
        escrow.refund(keccak256("fork-deal"));
        assertEq(seller.balance, 10 ether);
    }
}
