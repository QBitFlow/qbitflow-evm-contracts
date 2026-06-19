const ethers = require("ethers");
const { PERMIT2_ADDRESS } = require("./sigs");

/// Sign an ERC2612 permit on the TOKEN's domain. v2 uses this to (optionally)
/// grant Permit2 an ERC20 allowance gaslessly — set `spender = PERMIT2_ADDRESS`
/// and submit via `token.permit(...)`.
async function signERC2612Permit(token, owner, spender, value, deadline, provider) {
	const name = await token.name();
	const version = "1";
	const chainId = (await provider.getNetwork()).chainId;
	const nonce = await token.nonces(owner);

	const domain = { name, version, chainId, verifyingContract: token.target };

	const types = {
		Permit: [
			{ name: "owner", type: "address" },
			{ name: "spender", type: "address" },
			{ name: "value", type: "uint256" },
			{ name: "nonce", type: "uint256" },
			{ name: "deadline", type: "uint256" },
		],
	};

	const message = { owner: owner.address, spender, value, nonce, deadline };

	const sig = await owner.signTypedData(domain, types, message);
	const { v, r, s } = ethers.Signature.from(sig);
	return { v, r, s, nonce, deadline };
}

/// v2 helper: grant Permit2 an ERC20 allowance on `token` so subsequent Permit2-
/// signed flows can pull funds. Two paths:
///   - Permit-supporting tokens: gasless via ERC2612 permit-to-Permit2.
///   - Non-permit tokens: user does `approve(PERMIT2_ADDRESS, max)` (needs ETH).
/// This helper does the latter (simpler for tests; tests have free gas).
async function setupPermit2Approval(token, user, amount = ethers.MaxUint256) {
	const tx = await token.connect(user).approve(PERMIT2_ADDRESS, amount);
	await tx.wait();
}

module.exports = { signERC2612Permit, setupPermit2Approval };
