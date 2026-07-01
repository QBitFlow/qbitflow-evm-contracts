// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @dev Minimal EIP-3009 token for tests (USDC/EURC-style). Implements the
///      `transferWithAuthorization` (bytes-signature variant) the x402 "exact" EIP-3009 path
///      relies on, plus the per-authorizer nonce map for replay protection.
contract MockERC3009 is ERC20, EIP712 {
	uint8 private _decimals;

	bytes32 private constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
		"TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
	);

	mapping(address => mapping(bytes32 => bool)) private _authorizationStates;

	error AuthorizationUsed();
	error AuthorizationNotYetValid();
	error AuthorizationExpired();
	error InvalidAuthorizationSignature();

	constructor(string memory name_, string memory symbol_, uint8 decimals_)
		ERC20(name_, symbol_)
		EIP712(name_, "1")
	{
		_decimals = decimals_;
		_mint(msg.sender, 1e30);
	}

	function mint(address to, uint256 amount) external {
		_mint(to, amount);
	}

	function decimals() public view override returns (uint8) {
		return _decimals;
	}

	function authorizationState(address authorizer, bytes32 nonce) external view returns (bool) {
		return _authorizationStates[authorizer][nonce];
	}

	/// @dev EIP-3009: callable by anyone; transfers `from`→`to` if the signature is valid and
	///      the nonce is unused. Supports EOA (ECDSA) and EIP-1271 signers (like USDC v2).
	function transferWithAuthorization(
		address from,
		address to,
		uint256 value,
		uint256 validAfter,
		uint256 validBefore,
		bytes32 nonce,
		bytes calldata signature
	) external {
		if (block.timestamp <= validAfter) revert AuthorizationNotYetValid();
		if (block.timestamp >= validBefore) revert AuthorizationExpired();
		if (_authorizationStates[from][nonce]) revert AuthorizationUsed();

		bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(
			TRANSFER_WITH_AUTHORIZATION_TYPEHASH,
			from, to, value, validAfter, validBefore, nonce
		)));
		if (!SignatureChecker.isValidSignatureNow(from, digest, signature)) {
			revert InvalidAuthorizationSignature();
		}

		_authorizationStates[from][nonce] = true;
		_transfer(from, to, value);
	}
}
