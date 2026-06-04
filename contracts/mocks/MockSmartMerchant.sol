// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @dev Minimal EIP-1271 verifier (Safe-style). Returns the magic value when `signature` is a
///      valid ECDSA signature from `_authorizedSigner` over `_hash`. Used in tests.
contract MockSmartMerchant {
	bytes4 private constant EIP1271_MAGIC = 0x1626ba7e;
	address public authorizedSigner;

	constructor(address _authorizedSigner) {
		authorizedSigner = _authorizedSigner;
	}

	function isValidSignature(bytes32 _hash, bytes calldata _signature) external view returns (bytes4) {
		// _signature is r||s||v (65 bytes)
		require(_signature.length == 65, "bad sig length");
		bytes32 r;
		bytes32 s;
		uint8 v;
		assembly {
			r := calldataload(_signature.offset)
			s := calldataload(add(_signature.offset, 32))
			v := byte(0, calldataload(add(_signature.offset, 64)))
		}
		(address recovered, ECDSA.RecoverError err, ) = ECDSA.tryRecover(_hash, v, r, s);
		if (err == ECDSA.RecoverError.NoError && recovered == authorizedSigner) {
			return EIP1271_MAGIC;
		}
		return 0xffffffff;
	}
}
