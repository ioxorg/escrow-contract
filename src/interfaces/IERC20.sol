// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The subset of TRC20/ERC20 this escrow calls.
/// @dev `transfer` and `transferFrom` are declared as returning nothing on purpose. Tether's
///      token -- on TRON as on Ethereum -- omits the return value, so declaring `bool` here
///      would make every USDT call revert while decoding. Success is judged in
///      `TetheraEscrow` by inspecting the returndata instead.
interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external;
    function transferFrom(address from, address to, uint256 amount) external;
}
