// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

/// @dev Minimal EIP-3009 surface. USDC / EURC implement this; the x402 "exact" scheme
///      (EIP-3009 path) has the payer sign a `TransferWithAuthorization` that any caller can
///      submit. We use the `bytes signature` variant (USDC supports it) so EIP-1271 / packed
///      sigs work uniformly.
interface IERC3009 {
	/// @notice Execute a transfer the payer pre-authorized off-chain (gasless for the payer).
	/// @dev Transfers `value` from `from` to `to` if the signature is valid. Callable by anyone
	///      (msg.sender is irrelevant). Replay is prevented by the token's per-`from` `nonce`
	///      authorization-state map (a used nonce reverts).
	function transferWithAuthorization(
		address from,
		address to,
		uint256 value,
		uint256 validAfter,
		uint256 validBefore,
		bytes32 nonce,
		bytes calldata signature
	) external;

	/// @notice Whether a (`authorizer`, `nonce`) authorization has been used/cancelled.
	function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
}
