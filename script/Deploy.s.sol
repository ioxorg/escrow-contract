// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";

import {TetheraEscrow} from "../src/TetheraEscrow.sol";

/// @notice Deploys the escrow on an EVM chain (anvil, or a staging chain) for integration work.
/// @dev TRON itself is *not* deployed from here -- its transaction format is not Ethereum's and
///      `forge create` cannot produce it. Use the tronweb snippet in README.md with the artifact
///      this build already produces, `out/TetheraEscrow.sol/TetheraEscrow.json`. Keeping the two
///      paths from the same artifact is the point: what the tests exercised is what ships.
contract DeployEscrow is Script {
    function run() external returns (TetheraEscrow escrow) {
        address owner = vm.envAddress("ESCROW_OWNER");
        address feeCollector = vm.envAddress("ESCROW_FEE_COLLECTOR");
        address[] memory signers = vm.envAddress("ESCROW_SIGNERS", ",");
        uint256 threshold = vm.envUint("ESCROW_THRESHOLD");

        vm.startBroadcast();
        escrow = new TetheraEscrow(owner, feeCollector, signers, threshold);
        vm.stopBroadcast();

        console.log("escrow          ", address(escrow));
        console.log("owner           ", owner);
        console.log("threshold       ", threshold);
        console.log("signers         ", signers.length);
        console.logBytes32(escrow.domainSeparator());
    }
}
