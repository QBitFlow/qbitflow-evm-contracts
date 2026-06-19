const { ethers } = require("hardhat");

const DOMAIN_NAME = "QBitFlow";
const DOMAIN_VERSION = "1";

// Canonical Permit2 deployment address (same on all major chains, including local
// Hardhat once we deploy mocked Permit2 bytecode at this address via hardhat_setCode).
const PERMIT2_ADDRESS = "0x000000000022D473030F116dDEE9F6B43aC78BA3";

async function getDomain(system) {
	const { chainId } = await ethers.provider.getNetwork();
	return {
		name: DOMAIN_NAME,
		version: DOMAIN_VERSION,
		chainId,
		verifyingContract: await system.getAddress(),
	};
}

// SettleMode values match the on-chain enum.
const SettleMode = { Regular: 0, X402: 1, MerchantX402: 2 };

// v2 CREATE_SUBSCRIPTION_TYPEHASH includes maxAmountPerCycle — the cap is now bound
// by the user's create-time signature (v1 trust gap closed).
async function signCreateSubscription(
	system,
	signer,
	{
		to,
		tokenAddress,
		frequency,
		uuid,
		organization,
		referrer = ethers.ZeroAddress,
		referrerBps = 0,
		referrerDeadline = 0,
		sessionSigner = ethers.ZeroAddress,
		mode = SettleMode.Regular,
		maxAmountPerCycle,
	},
) {
	if (maxAmountPerCycle === undefined) {
		throw new Error("signCreateSubscription: maxAmountPerCycle is required (v2)");
	}
	const domain = await getDomain(system);
	const types = {
		createSubscription: [
			{ name: "merchant", type: "address" },
			{ name: "tokenAddress", type: "address" },
			{ name: "frequency", type: "uint32" },
			{ name: "uuid", type: "bytes16" },
			{ name: "organization", type: "address" },
			{ name: "referrer", type: "address" },
			{ name: "referrerBps", type: "uint16" },
			{ name: "referrerDeadline", type: "uint256" },
			{ name: "sessionSigner", type: "address" },
			{ name: "mode", type: "uint8" },
			{ name: "maxAmountPerCycle", type: "uint256" },
		],
	};
	const message = {
		merchant: to,
		tokenAddress,
		frequency,
		uuid,
		organization,
		referrer,
		referrerBps,
		referrerDeadline,
		sessionSigner,
		mode,
		maxAmountPerCycle,
	};
	const sig = await signer.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

async function signBatchAttestation(system, signer, { uuid, firstNonce, lastNonce, totalAmount, receiptsMerkleRoot }) {
	const domain = await getDomain(system);
	const types = {
		BatchAttestation: [
			{ name: "uuid", type: "bytes16" },
			{ name: "firstNonce", type: "uint64" },
			{ name: "lastNonce", type: "uint64" },
			{ name: "totalAmount", type: "uint256" },
			{ name: "receiptsMerkleRoot", type: "bytes32" },
		],
	};
	const message = { uuid, firstNonce, lastNonce, totalAmount, receiptsMerkleRoot };
	return signer.signTypedData(domain, types, message); // returns raw bytes hex
}

async function signRotateSessionSigner(system, subscriber, { uuid, newSessionSigner, nonce }) {
	const domain = await getDomain(system);
	const types = {
		rotateSessionSigner: [
			{ name: "uuid", type: "bytes16" },
			{ name: "newSessionSigner", type: "address" },
			{ name: "nonce", type: "uint256" },
		],
	};
	const message = { uuid, newSessionSigner, nonce };
	const sig = await subscriber.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

// Build a Merkle leaf hash for a Receipt.
function buildReceiptLeaf({ uuid, nonce, expiry, amount, requestHash, sessionSigner }) {
	const coder = ethers.AbiCoder.defaultAbiCoder();
	const encoded = coder.encode(
		["bytes16", "uint64", "uint64", "uint256", "bytes32", "address"],
		[uuid, nonce, expiry, amount, requestHash, sessionSigner],
	);
	return ethers.keccak256(encoded);
}

// OpenZeppelin-style binary Merkle tree (sorted-pair hashing).
function buildMerkleTree(leaves) {
	if (leaves.length === 0) throw new Error("empty leaves");
	let layer = leaves.slice();
	const layers = [layer.slice()];
	while (layer.length > 1) {
		const next = [];
		for (let i = 0; i < layer.length; i += 2) {
			if (i + 1 === layer.length) {
				next.push(layer[i]);
			} else {
				const [a, b] = [layer[i], layer[i + 1]].sort();
				next.push(ethers.keccak256(ethers.concat([a, b])));
			}
		}
		layer = next;
		layers.push(layer.slice());
	}
	const root = layer[0];
	const proofFor = (leafIndex) => {
		const proof = [];
		let idx = leafIndex;
		for (let i = 0; i < layers.length - 1; i++) {
			const layerArr = layers[i];
			const sibling = idx % 2 === 0 ? layerArr[idx + 1] : layerArr[idx - 1];
			if (sibling !== undefined) proof.push(sibling);
			idx = Math.floor(idx / 2);
		}
		return proof;
	};
	return { root, proofFor };
}

// Convenience: an empty referrer matching the "no referrer" semantics.
const EMPTY_REFERRER = { referrer: ethers.ZeroAddress, feeBps: 0, deadline: 0 };

// processPayment (native ETH) — operator-signed, binds value + deadline + fee config
// so the user can submit the tx themselves with a trusted operator authorization.
async function signProcessPayment(system, ownerSigner, {
	merchant,
	uuid,
	value,
	deadline,
	platformFeeBps = 0,
	organization = ethers.ZeroAddress,
	organizationFeeBps = 0,
	referrer = ethers.ZeroAddress,
	referrerBps = 0,
	referrerDeadline = 0,
}) {
	const domain = await getDomain(system);
	const types = {
		processPayment: [
			{ name: "merchant", type: "address" },
			{ name: "uuid", type: "bytes16" },
			{ name: "value", type: "uint256" },
			{ name: "deadline", type: "uint256" },
			{ name: "platformFeeBps", type: "uint16" },
			{ name: "organization", type: "address" },
			{ name: "organizationFeeBps", type: "uint16" },
			{ name: "referrer", type: "address" },
			{ name: "referrerBps", type: "uint16" },
			{ name: "referrerDeadline", type: "uint256" },
		],
	};
	const message = {
		merchant, uuid, value, deadline,
		platformFeeBps, organization, organizationFeeBps,
		referrer, referrerBps, referrerDeadline,
	};
	const sig = await ownerSigner.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

async function signCancelSubscription(system, signer, uuid) {
	const domain = await getDomain(system);
	const types = {
		cancelSubscription: [{ name: "uuid", type: "bytes16" }],
	};
	const message = { uuid };
	const sig = await signer.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

// v2: renamed to align with new typehash ("updateMaxAmountPerCycle"). Kept legacy
// export `signUpdateMaxAmount` as alias for callers not yet migrated.
async function signUpdateMaxAmountPerCycle(system, signer, { uuid, newMaxAmountPerCycle, nonce }) {
	const domain = await getDomain(system);
	const types = {
		updateMaxAmountPerCycle: [
			{ name: "uuid", type: "bytes16" },
			{ name: "newMaxAmountPerCycle", type: "uint256" },
			{ name: "nonce", type: "uint256" },
		],
	};
	const message = { uuid, newMaxAmountPerCycle, nonce };
	const sig = await signer.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

async function signUpdateOwner(system, signer, { newOwner, nonce }) {
	const domain = await getDomain(system);
	const types = {
		updateOwner: [
			{ name: "newOwner", type: "address" },
			{ name: "nonce", type: "uint256" },
		],
	};
	const message = { newOwner, nonce };
	const sig = await signer.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

async function signUpdateCosigner(system, signer, { newCosigner, nonce }) {
	const domain = await getDomain(system);
	const types = {
		updateCosigner: [
			{ name: "newCosigner", type: "address" },
			{ name: "nonce", type: "uint256" },
		],
	};
	const message = { newCosigner, nonce };
	const sig = await signer.signTypedData(domain, types, message);
	return ethers.Signature.from(sig);
}

// ---------- Permit2 helpers (v2) ----------

// Permit2's EIP-712 domain (no version field; canonical contract per chain).
async function getPermit2Domain() {
	const { chainId } = await ethers.provider.getNetwork();
	return {
		name: "Permit2",
		chainId,
		verifyingContract: PERMIT2_ADDRESS,
	};
}

// Sign a Permit2 PermitSingle granting `spender` an allowance to spend `amount` of
// `token` on behalf of `owner`, valid until `expiration` (Permit2's internal
// timestamp) and consumable until `sigDeadline` (sig validity).
async function signPermit2PermitSingle(signer, { token, amount, expiration, nonce, spender, sigDeadline }) {
	const domain = await getPermit2Domain();
	const types = {
		PermitSingle: [
			{ name: "details", type: "PermitDetails" },
			{ name: "spender", type: "address" },
			{ name: "sigDeadline", type: "uint256" },
		],
		PermitDetails: [
			{ name: "token", type: "address" },
			{ name: "amount", type: "uint160" },
			{ name: "expiration", type: "uint48" },
			{ name: "nonce", type: "uint48" },
		],
	};
	const message = {
		details: { token, amount, expiration, nonce },
		spender,
		sigDeadline,
	};
	return signer.signTypedData(domain, types, message); // raw bytes hex
}

// Build a Permit2Data struct for use in createSubscription / extendAllowance /
// processTokenPayment calls.
async function buildPermit2Data(
	signer,
	{ token, amount, expiration, nonce, spender, sigDeadline }
) {
	const signature = await signPermit2PermitSingle(signer, {
		token, amount, expiration, nonce, spender, sigDeadline,
	});
	return {
		permit: {
			details: { token, amount, expiration, nonce },
			spender,
			sigDeadline,
		},
		signature,
	};
}

// Build a Permit2 SignatureTransfer + witness struct for the trustless `processTokenPayment`.
// The single signature binds the merchant, exact amount (service + gas), fee split, gas slice
// and uuid via the `TokenPayment` witness — matching the contract's TOKEN_PAYMENT_WITNESS type.
// `witness` carries { to, gasAmount, platformFeeBps, organization, organizationFeeBps, referrer,
// referrerBps, referrerDeadline, uuid }; `spender` is the QBitFlow contract address.
async function buildPermit2WitnessData(
	signer,
	{ token, amount, nonce, deadline, spender, witness }
) {
	const domain = await getPermit2Domain();
	const types = {
		PermitWitnessTransferFrom: [
			{ name: "permitted", type: "TokenPermissions" },
			{ name: "spender", type: "address" },
			{ name: "nonce", type: "uint256" },
			{ name: "deadline", type: "uint256" },
			{ name: "witness", type: "TokenPayment" },
		],
		TokenPermissions: [
			{ name: "token", type: "address" },
			{ name: "amount", type: "uint256" },
		],
		TokenPayment: [
			{ name: "to", type: "address" },
			{ name: "token", type: "address" },
			{ name: "amount", type: "uint256" },
			{ name: "gasAmount", type: "uint256" },
			{ name: "platformFeeBps", type: "uint16" },
			{ name: "organization", type: "address" },
			{ name: "organizationFeeBps", type: "uint16" },
			{ name: "referrer", type: "address" },
			{ name: "referrerBps", type: "uint16" },
			{ name: "referrerDeadline", type: "uint256" },
			{ name: "uuid", type: "bytes16" },
		],
	};
	const message = {
		permitted: { token, amount },
		spender,
		nonce,
		deadline,
		witness: {
			to: witness.to,
			token,
			amount,
			gasAmount: witness.gasAmount,
			platformFeeBps: witness.platformFeeBps,
			organization: witness.organization,
			organizationFeeBps: witness.organizationFeeBps,
			referrer: witness.referrer,
			referrerBps: witness.referrerBps,
			referrerDeadline: witness.referrerDeadline,
			uuid: witness.uuid,
		},
	};
	const signature = await signer.signTypedData(domain, types, message);
	return {
		permit: { permitted: { token, amount }, nonce, deadline },
		signature,
	};
}

// ---------- EIP-3009 TransferWithAuthorization (for processX402PaymentExact) ----------

// Sign a standard EIP-3009 TransferWithAuthorization against the TOKEN's EIP-712 domain
// (name = token name, version "1"). This is exactly what a conventional x402 client produces;
// no QBitFlow-specific witness. `to` is the QBitFlow contract; `value` is the full signed amount.
async function signTransferWithAuthorization(token, signer, { from, to, value, validAfter, validBefore, nonce }) {
	const { chainId } = await ethers.provider.getNetwork();
	const domain = {
		name: await token.name(),
		version: "1",
		chainId,
		verifyingContract: await token.getAddress(),
	};
	const types = {
		TransferWithAuthorization: [
			{ name: "from", type: "address" },
			{ name: "to", type: "address" },
			{ name: "value", type: "uint256" },
			{ name: "validAfter", type: "uint256" },
			{ name: "validBefore", type: "uint256" },
			{ name: "nonce", type: "bytes32" },
		],
	};
	const message = { from, to, value, validAfter, validBefore, nonce };
	return signer.signTypedData(domain, types, message); // raw bytes hex
}

// Build the Eip3009Auth struct for processX402PaymentExact (signature over the token domain).
async function buildEip3009Auth(token, signer, { from, to, value, validAfter, validBefore, nonce }) {
	const signature = await signTransferWithAuthorization(token, signer, {
		from, to, value, validAfter, validBefore, nonce,
	});
	return { validAfter, validBefore, nonce, signature };
}

const ZERO_SIG = { v: 0, r: ethers.ZeroHash, s: ethers.ZeroHash };

module.exports = {
	getDomain,
	getPermit2Domain,
	signCreateSubscription,
	signProcessPayment,
	signCancelSubscription,
	signUpdateMaxAmountPerCycle,
	signUpdateOwner,
	signUpdateCosigner,
	signBatchAttestation,
	signRotateSessionSigner,
	signPermit2PermitSingle,
	buildPermit2Data,
	buildPermit2WitnessData,
	signTransferWithAuthorization,
	buildEip3009Auth,
	buildReceiptLeaf,
	buildMerkleTree,
	SettleMode,
	ZERO_SIG,
	EMPTY_REFERRER,
	PERMIT2_ADDRESS,
};
