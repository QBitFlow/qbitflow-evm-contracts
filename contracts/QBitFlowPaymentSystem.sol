// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

import "./IQBitFlowPaymentSystem.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import { IPermit2, PERMIT2_ADDRESS } from "./interfaces/IPermit2.sol";
import { IERC3009 } from "./interfaces/IERC3009.sol";
import { QBitFlowProxy } from "./proxy/QBitFlowProxy.sol";
import { QBitFlowProxyFactory } from "./proxy/QBitFlowProxyFactory.sol";


/// @dev v2 design summary:
///   - Per-subscription proxies (CREATE2 from uuid) — strict allowance isolation.
///   - Uniform Permit2 routing for all ERC20 transfers (any ERC20, ERC2612 or not).
///   - `maxAmountPerCycle` committed to the user-signed digest (closes the v1 trust gap).
///   - Per-cycle accounting via `currentCycleUsed` (replaces `currentPaymentAmount`).
///   - `tx.gasprice` directly in the gas refund (operator no longer trusted on gas price).
/// @dev Only standard ERC-20 tokens supported. Fee-on-transfer / rebasing tokens
///      are NOT supported (off-chain operator gates onboarding).

/**
 * @title QBitFlowPaymentSystem (v2)
 * @notice Non-custodial payment & subscription system with strict per-sub allowance isolation.
 * @author QBitFlow Team
 */
contract QBitFlowPaymentSystem is IQBitFlowPaymentSystem, ReentrancyGuard, EIP712 {

	// --- Fee policy ---
	uint16 private constant FEE_DENOMINATOR = 10000;
	uint32 private constant MIN_FREQUENCY = 1 hours;           // drain-rate cap floor
	// uint32 private constant MIN_FREQUENCY = 60;           // drain-rate cap floor
	uint16 private constant MIN_FEE_PLATFORM_BPS = 50;     // 0.5% min platform fee
	uint16 public  constant MAX_FEE_PLATFORM_BPS = 1500;       // 15% max platform fee
	uint16 public  constant MAX_FEE_ORGANIZATION_BPS = 5000;   // 50% max org fee
	uint16 public  constant MAX_FEE_REFERRER_BPS = 5000;       // 50% of platform fee max

	// --- Gas refund policy ---
	// Hard ceiling on the wei cost the operator can claim. Trust-minimizing: no owner knob.
	// Sized to never bind during honest operation (~0.005-0.02 ETH per heavy tx on L1).
	uint256 public constant MAX_GAS_REFUND_WEI = 0.1 ether;

	// Per-callsite `overhead` literals fed into the `gasRefund` modifier — tuned via the
	// `gasRefund.spec.js` ratio benchmark to keep refund/actual within [0.98, 1.15].
	// MUST be re-tuned for v2 because:
	//   - createSubscription now also deploys a CREATE2 proxy clone (~50k extra gas)
	//   - All settles route through Permit2 (~3-5k extra gas per pull)
	//   - extendAllowance is a new function with no v1 baseline
	// Tuned via gasRefund.spec.js (v2 first pass). Iterate further to tighten to [0.98, 1.15].
	// Two CREATE overheads because Regular bills the first cycle in the body (more body gas,
	// less overhead needed); PAYG (X402/MerchantX402) skips the initial bill (less body gas,
	// more overhead needed).
	uint32 private constant CREATE_REGULAR_OVERHEAD = 12_000;   // createSubscription (Regular)
	uint32 private constant CREATE_PAYG_OVERHEAD = 74_000;      // createSubscription (X402/MerchantX402)
	uint32 private constant EXECUTE_OVERHEAD = 0;               // executeSubscription
	uint32 private constant SETTLE_X402_OVERHEAD = 4_000;       // settleX402Batch
	uint32 private constant SETTLE_MERCHANT_X402_OVERHEAD = 4_000;   // settleMerchantX402Batch (re-tune via gas harness)
	uint32 private constant UPDATE_MAX_OVERHEAD = 58_000;       // updateMaxAmountPerCycle (digest re-hash + nonce)
	uint32 private constant EXTEND_OVERHEAD = 44_000;           // extendAllowance (Permit2 sig consume)
	uint32 private constant ROTATE_PLAIN_OVERHEAD = 59_500;     // rotate*Signer (plain)
	uint32 private constant ROTATE_ATOMIC_OVERHEAD = 8_000;     // rotate*Signer (atomic settle, warm Permit2 slots)
	uint32 private constant STOPPED_CLOSE_X402_OVERHEAD = 170_000;       // manual refund in x402 final-billing
	uint32 private constant STOPPED_CLOSE_MERCHANT_X402_OVERHEAD = 170_000;   // manual refund in MerchantX402 final-billing (re-tune)
	uint32 private constant STOPPED_CLOSE_ROTATE_OVERHEAD = 190_000;     // manual refund in rotate*Signer stopped close

	// Per-call cap on how much updateMaxAmountPerCycle can raise the cap.
	// 30000 / 10000 = 3x. Phishing protection that makes "trick the user into approving an
	// absurd jump" require multiple txs across periods.
	uint16 public constant MAX_INCREASE_FACTOR_BPS = 30_000;

	// --- State ---
	address payable private owner;
	address private cosigner;

	mapping(bytes16 => Subscription) private subscriptions;

	// Per-signer nonce for replay protection on signed admin operations
	// (updateMaxAmountPerCycle, updateOwner, updateCosigner, rotateSessionSigner).
	mapping(address => uint256) private nonces;

	QBitFlowProxyFactory public immutable factory;

	// --- Typehashes ---

	bytes32 private constant NATIVE_PAYMENT_TYPEHASH = keccak256(
		"ProcessPayment(address merchant,bytes16 uuid,uint256 value,uint256 deadline,uint16 platformFeeBps,address organization,uint16 organizationFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline)"
	);

	// createSubscription: signed by the subscriber. Binds referrer + sessionSigner + mode
	// AND the spending caps (maxAmountPerCycle) — v2 fix: v1 omitted the cap from the digest.
	// The platform and organization fee bps are deliberately NOT bound: the operator passes them
	// on every bill so QBitFlow (volume-based pricing) and the organization can change their rates
	// during a subscription's life, in either direction, without every subscriber re-signing. This
	// is an operator trust assumption, bounded on-chain: the rates are capped (MAX_FEE_PLATFORM_BPS,
	// MAX_FEE_ORGANIZATION_BPS), every recipient is bound here (so a rate change can't pay a new
	// party), and the subscriber never pays more than maxAmountPerCycle. Within those caps a
	// compromised operator can shift part of each bill from the merchant to the fee recipients
	// (SPEC §0.1, P-61).
	bytes32 private constant CREATE_SUBSCRIPTION_TYPEHASH = keccak256(
		"CreateSubscription(address merchant,address tokenAddress,uint32 frequency,bytes16 uuid,address organization,address referrer,uint16 referrerBps,uint256 referrerDeadline,address sessionSigner,uint8 mode,uint256 maxAmountPerCycle)"
	);

	bytes32 private constant CANCEL_SUBSCRIPTION_TYPEHASH = keccak256(
		"CancelSubscription(bytes16 uuid)"
	);

	bytes32 private constant UPDATE_MAX_AMOUNT_TYPEHASH = keccak256(
		"UpdateMaxAmountPerCycle(bytes16 uuid,uint256 newMaxAmountPerCycle,uint256 nonce)"
	);

	bytes32 private constant UPDATE_OWNER_TYPEHASH = keccak256(
		"UpdateOwner(address newOwner,uint256 nonce)"
	);

	bytes32 private constant UPDATE_COSIGNER_TYPEHASH = keccak256(
		"UpdateCosigner(address newCosigner,uint256 nonce)"
	);

	bytes32 private constant BATCH_ATTESTATION_TYPEHASH = keccak256(
		"BatchAttestation(bytes16 uuid,uint64 firstNonce,uint64 lastNonce,uint256 totalAmount,bytes32 receiptsMerkleRoot)"
	);

	bytes32 private constant ROTATE_SESSION_SIGNER_TYPEHASH = keccak256(
		"RotateSessionSigner(bytes16 uuid,address newSessionSigner,uint256 nonce)"
	);

	// x402 one-shot payment receipt — bound to the Permit2 PermitTransferFrom sig via
	// processX402PaymentExact uses manual gas accounting (no modifier wrapping). This constant
	// fills the off-body envelope: the gasleft() snapshot for the anti-inflation guard is taken
	// BEFORE the distribution legs + emits, so the overhead covers that post-snapshot work.
	// Tune via the gas-refund harness.
	uint32 private constant X402_EXACT_OVERHEAD = 30_000;

	// x402: max factor (bps) by which the operator-supplied `gasAmount` may exceed the actual
	// on-chain gas cost — buffer for quote-vs-actual drift. 15000 = 1.5×. Guards against the
	// operator inflating the gas slice to swallow the merchant's payout.
	uint16 private constant MAX_GAS_CLAIM_FACTOR_BPS = 15000;

	// processTokenPayment witness — the user's single Permit2 SignatureTransfer signature commits
	// the merchant, exact amount (service + gas), fee split, gas slice, and uuid via this witness,
	// so a compromised operator cannot redirect the payout or re-fee it. The off-chain SDK MUST
	// build the EIP-712 witness with this exact field order / type string (real Permit2 verifies it;
	// the test MockPermit2 stubs sig verification).
	bytes32 private constant TOKEN_PAYMENT_WITNESS_TYPEHASH = keccak256(
		"TokenPayment(address to,address token,uint256 amount,uint256 gasAmount,uint16 platformFeeBps,address organization,uint16 organizationFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline,bytes16 uuid)"
	);
	string private constant TOKEN_PAYMENT_WITNESS_TYPE_STRING =
		"TokenPayment witness)TokenPayment(address to,address token,uint256 amount,uint256 gasAmount,uint16 platformFeeBps,address organization,uint16 organizationFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline,bytes16 uuid)TokenPermissions(address token,uint256 amount)";

	// --- Constructor ---
	constructor(address _cosigner) EIP712("QBitFlow", "1") {
		factory = new QBitFlowProxyFactory(address(this));
		owner = payable(msg.sender);
		cosigner = _cosigner;
	}

	// ====================================================================
	// Identity / admin views
	// ====================================================================

	function ownerAddress() external view returns (address) { return owner; }
	function cosignerAddress() external view returns (address) { return cosigner; }
	function nonceOf(address signer) external view returns (uint256) { return nonces[signer]; }

	// ====================================================================
	// Modifiers
	// ====================================================================

	modifier onlyOwner() {
		if (msg.sender != owner) revert InvalidSigner();
		_;
	}

	/// @dev Refunds gas to the operator in tokens at the end of a wrapped call.
	///      `tx.gasprice` is the actual price the operator paid — no operator-supplied
	///      gas-price field, no trust required there. `tokenPriceInWei` is operator-
	///      supplied (capped by MAX_GAS_REFUND_WEI to bound abuse).
	///      The per-cycle cap is enforced inside `_refundGas`.
	modifier gasRefund(
		uint256 tokenPriceInWei,
		bytes16 uuid,
		address signer,
		address token,
		uint32 overhead,
		bool bestEffort
	) {
		uint256 initialGas = gasleft();
		_;
		_refundGas(initialGas, tokenPriceInWei, uuid, signer, token, overhead, bestEffort);
	}

	// ====================================================================
	// Owner / cosigner rotation
	// ====================================================================

	function updateOwner(address newOwner, uint256 nonce, Signature calldata cosignerSig)
		external onlyOwner
	{
		if (newOwner == address(0) || newOwner == owner || newOwner == cosigner || newOwner == address(this)) revert InvalidAddress();
		_consumeNonce(cosigner, nonce);

		_validateSignature(
			abi.encode(UPDATE_OWNER_TYPEHASH, newOwner, nonce),
			cosigner, cosignerSig
		);

		owner = payable(newOwner);
		emit OwnerUpdated(newOwner);
	}

	function updateCosigner(address newCosigner, uint256 nonce, Signature calldata cosignerSig)
		external onlyOwner
	{
		if (newCosigner == address(0) || newCosigner == owner || newCosigner == cosigner || newCosigner == address(this)) revert InvalidAddress();
		_consumeNonce(cosigner, nonce);

		_validateSignature(
			abi.encode(UPDATE_COSIGNER_TYPEHASH, newCosigner, nonce),
			cosigner, cosignerSig
		);

		cosigner = newCosigner;
		emit CosignerUpdated(newCosigner);
	}

	function _consumeNonce(address signer, uint256 expected) internal {
		if (nonces[signer] != expected) revert InvalidNonce();
		unchecked { nonces[signer] = expected + 1; }
	}

	// ====================================================================
	// Gas refund (token transfer from user to operator)
	// ====================================================================

	function _computeRefundGas(uint256 initialGas, uint256 tokenPriceInWei, uint32 overhead) internal view returns (uint256) {
		if (tokenPriceInWei == 0) revert InvalidGasRefundParams();

		// Ceiling division — parity with Solana's compute_refund.
		uint256 gasUsed = initialGas - gasleft() + 23000 + overhead;

		uint256 gasCostInWei = gasUsed * tx.gasprice;
		if (gasCostInWei > MAX_GAS_REFUND_WEI) revert GasRefundExceedsCap();

		uint256 gasRefundInTokens = (gasCostInWei * tokenPriceInWei + 1e18 - 1) / 1e18;
		return gasRefundInTokens;
	}

	/// @dev Pulls `gasUsed * tx.gasprice` (converted to tokens via `tokenPriceInWei`) from
	///      the user to the operator. Caller must guarantee a real refund happens — there's
	///      no try/catch, no `GasRefundFailed` event; any failure reverts the whole tx.
	/// @dev Only subscriptions use the gas-refund modifier now — one-time payments
	///      (`processTokenPayment` / `processX402PaymentExact`) fund gas from a slice of the
	///      user-signed amount instead. The refund is pulled from the per-sub proxy.
	function _refundGas(
		uint256 initialGas,
		uint256 tokenPriceInWei,
		bytes16 uuid,
		address signer,
		address token,
		uint32 overhead,
		bool bestEffort
	) internal returns (uint256) {
		uint256 gasRefundInTokens = _computeRefundGas(initialGas, tokenPriceInWei, overhead);

		Subscription storage subscription = subscriptions[uuid];
		// If the sub was cancelled in-flow (PAYG final-billing), the caller invoked
		// _refundGas() explicitly BEFORE deletion. The modifier's later auto-refund
		// would have nothing to charge against — early-return cleanly.
		if (!subscription.active) return gasRefundInTokens;


		// Enforce the per-cycle cap, which includes the gas fees
		if (subscription.currentCycleUsed + gasRefundInTokens > subscription.maxAmountPerCycle) {
			revert MaxAmountPerCycleExceeded();
		}

		address proxy = factory.predictProxy(uuid);

		// For some cases, (eg increasing allowance or updating max Amount per cycle we don't enforce the gas refund to prevent the user being stuck in a state where they can't update their subscription. In these cases, we try to pull the gas refund but don't revert if it fails.)
		if (bestEffort) {
			try QBitFlowProxy(proxy).pull(token, signer, owner, gasRefundInTokens) {
				unchecked { subscription.currentCycleUsed += gasRefundInTokens; }
			} catch {}
		} else {
			QBitFlowProxy(proxy).pull(token, signer, owner, gasRefundInTokens);
			unchecked { subscription.currentCycleUsed += gasRefundInTokens; }
		}

		emit GasRefundProcessed(uuid, gasRefundInTokens);
		return gasRefundInTokens;
	}

	// ====================================================================
	// Fee math
	// ====================================================================

	function calculateFee(
		uint256 amount,
		Fee calldata fees
	) public view override returns (Amounts memory amounts) {
		if (amount == 0) revert ZeroAmount();

		uint32 platformFeeBps = fees.platformFeeBps;
		OrganizationFee calldata organizationFee = fees.organizationFee;
		ReferrerFee calldata referrerFee = fees.referrerFee;

		if (platformFeeBps > MAX_FEE_PLATFORM_BPS) revert InvalidFeePercentage();
		if (organizationFee.feeBps > MAX_FEE_ORGANIZATION_BPS) revert OrganizationFeePercentageTooHigh();
		if (referrerFee.feeBps > MAX_FEE_REFERRER_BPS) revert ReferrerFeePercentageTooHigh();

		if (platformFeeBps < MIN_FEE_PLATFORM_BPS) platformFeeBps = MIN_FEE_PLATFORM_BPS;

		uint256 grossPlatformFee = (amount * platformFeeBps) / FEE_DENOMINATOR;

		// Referrer fee is a portion of the platform fee, so it doesn't dilute the org fee, nor the merchant's net amount.
		if (referrerFee.deadline >= block.timestamp && referrerFee.feeBps > 0) {
			amounts.referralFeeAmount = (grossPlatformFee * referrerFee.feeBps) / FEE_DENOMINATOR;
		}
		amounts.platformFeeAmount = grossPlatformFee - amounts.referralFeeAmount;

		if (organizationFee.feeBps > 0) {
			amounts.orgFeeAmount = ((amount - grossPlatformFee) * organizationFee.feeBps) / FEE_DENOMINATOR;
		}

		amounts.merchantAmount = amount - grossPlatformFee - amounts.orgFeeAmount;
	}

	function _validateFeeRecipients(address recipient, OrganizationFee calldata org, ReferrerFee calldata ref)
		internal view
	{
		if (org.feeBps > 0) {
			if (org.organization == address(0)) revert InvalidAddress();
			if (org.organization == owner) revert DuplicateFeeRecipient();
			if (recipient == org.organization) revert InvalidAddress();
		}

		if (ref.feeBps > 0) {
			if (ref.referrer == address(0)) revert InvalidAddress();
			if (ref.referrer == owner) revert DuplicateFeeRecipient();
			if (recipient == ref.referrer) revert InvalidAddress();
			if (org.feeBps > 0 && ref.referrer == org.organization) revert DuplicateFeeRecipient();
		}
	}

	// ====================================================================
	// Proxy lifecycle helpers
	// ====================================================================

	/// @dev Returns the per-sub proxy address, deploying it if not already present.
	///      Safe to call multiple times for the same uuid; the proxy is stateless so
	///      reusing one from a previously-cancelled sub has no contamination risk.
	function _ensureProxy(bytes16 uuid) internal returns (address proxy) {
		proxy = factory.predictProxy(uuid);
		if (proxy.code.length == 0) {
			address deployed = factory.createProxy(uuid);
			emit ProxyDeployed(uuid, deployed);
			return deployed;
		}
	}

	// ====================================================================
	// Signature verification helpers
	// ====================================================================

	/// @dev Verifies an EIP-712 signature against the contract's domain. Used for
	///      cancel, updateMaxAmountPerCycle, rotateSessionSigner, updateOwner,
	///      updateCosigner. Returns false on invalid sig (caller decides revert vs no-op).
	function _validateSignature(bytes memory structEncoding, address signer, Signature memory signature)
		internal view  returns (bytes32)
	{
		bytes32 digest = _hashTypedDataV4(keccak256(structEncoding));

		address recovered = ECDSA.recover(digest, signature.v, signature.r, signature.s);
		if (recovered == address(0) || recovered != signer) {
			revert InvalidSignature();
		}

		return digest;
	}

	/// @dev Recomputes the subscription's create-time digest from caller-supplied params
	///      (sessionSigner included) and reverts if it doesn't match the stored digest.
	///      The digest is the canonical commitment for: merchant, token, frequency,
	///      organization, referrer (addr/bps/deadline), sessionSigner, mode, AND
	///      maxAmountPerCycle (v2 fix). Platform and organization fee bps are not part of it
	///      (see CREATE_SUBSCRIPTION_TYPEHASH).
	function _verifySubscriptionDigest(
		Subscription storage subscription,
		Data calldata data,
		uint32 frequency,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner
	) internal view {
		bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(
			CREATE_SUBSCRIPTION_TYPEHASH,
			data.to,
			data.tokenAddress,
			frequency,
			data.uuid,
			organizationFee.organization,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			sessionSigner,
			uint8(subscription.mode),
			subscription.maxAmountPerCycle
		)));
		if (digest != subscription.digest) revert InvalidSignature();
	}

	// ====================================================================
	// One-time payment — native ETH
	// ====================================================================

	function processPayment(
		address payable merchant,
		bytes16 uuid,
		Fee calldata fees,
		uint256 deadline,
		Signature calldata ownerSignature
	) external payable override nonReentrant {
		if (merchant == address(0) || merchant == msg.sender) revert InvalidAddress();

		if (block.timestamp > deadline) revert Expired();

		// Validate the owner signature (native payments are sent directly by the user, bypassing the operator, we enforce the parameters via an on-chain signature check against the `owner` address).
		// IMPORTANT: every field listed in NATIVE_PAYMENT_TYPEHASH must appear here in the
		// SAME ORDER. Missing one silently produces an EIP-712 hash mismatch (the sig won't
		// recover to the operator and the tx reverts with InvalidSignature).
		_validateSignature(
			abi.encode(NATIVE_PAYMENT_TYPEHASH,
				merchant, uuid,
				msg.value,
				deadline,
				fees.platformFeeBps,
				fees.organizationFee.organization, fees.organizationFee.feeBps,
				fees.referrerFee.referrer, fees.referrerFee.feeBps, fees.referrerFee.deadline
			),
			owner, ownerSignature
		);

		_validateFeeRecipients(merchant, fees.organizationFee, fees.referrerFee);

		Amounts memory amounts = calculateFee(msg.value, fees);

		(bool feeSuccess, ) = owner.call{value: amounts.platformFeeAmount}("");
		if (!feeSuccess) revert TransferFailed("Transfer fee to recipient failed");

		if (amounts.orgFeeAmount > 0) {
			(bool orgFeeSuccess, ) = fees.organizationFee.organization.call{value: amounts.orgFeeAmount}("");
			if (!orgFeeSuccess) revert TransferFailed("Transfer organization fee failed");
		}

		if (amounts.referralFeeAmount > 0) {
			(bool refSuccess, ) = fees.referrerFee.referrer.call{value: amounts.referralFeeAmount}("");
			if (!refSuccess) revert TransferFailed("Transfer referrer fee failed");
		}

		(bool merchantSuccess, ) = merchant.call{value: amounts.merchantAmount}("");
		if (!merchantSuccess) revert TransferFailed("Transfer to merchant failed");

		emit PaymentProcessed(uuid, msg.sender, merchant, address(0), amounts);
	}

	// ====================================================================
	// One-time payment — ERC20 via Permit2
	// ====================================================================

	/// @notice One-time ERC20 payment, trustless via Permit2 SignatureTransfer + witness. The user
	///         signs ONE Permit2 message whose witness binds the merchant (`data.to`), the exact
	///         `data.amount` (= service + `gasAmount`), the full fee split, the gas slice, and the
	///         uuid — so a compromised operator cannot redirect the payout, re-fee it, or change the
	///         amount. The gas is folded into the signed amount (one-shot SignatureTransfer can't do
	///         a second pull): the contract carves out `gasAmount` for the operator and splits the
	///         remainder, exactly like `processX402PaymentExact`.
	/// @dev Manual gas accounting (no `gasRefund` modifier). The anti-inflation guard caps `gasAmount`
	///      at the actual gas cost × the safety factor, so even a user-signed `gasAmount` can't be
	///      inflated past reality.
	function processTokenPayment(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		Permit2WitnessData calldata permitData,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner {
		uint256 initialGas = gasleft();

		// The user's single Permit2 signature commits all of these via the witness. The on-chain
		// requires below ensure the pulled token/amount match what the witness (and the split) use.
		if (permitData.permit.permitted.token != data.tokenAddress) revert InvalidAddress();
		if (permitData.permit.permitted.amount != data.amount) revert AmountMismatch();

		bytes32 witness = keccak256(abi.encode(
			TOKEN_PAYMENT_WITNESS_TYPEHASH,
			data.to,
			data.tokenAddress,
			data.amount,
			gasAmount,
			fees.platformFeeBps,
			fees.organizationFee.organization,
			fees.organizationFee.feeBps,
			fees.referrerFee.referrer,
			fees.referrerFee.feeBps,
			fees.referrerFee.deadline,
			data.uuid
		));

		// Pull the full signed amount into this contract (no proxy — QBitFlow is the spender for
		// one-time payments). permitWitnessTransferFrom binds the witness into the user's signature.
		IPermit2(PERMIT2_ADDRESS).permitWitnessTransferFrom(
			permitData.permit,
			IPermit2.SignatureTransferDetails({ to: address(this), requestedAmount: data.amount }),
			data.from,
			witness,
			TOKEN_PAYMENT_WITNESS_TYPE_STRING,
			permitData.signature
		);

		Amounts memory amounts = _splitAndPay(data, fees, gasAmount);

		// Anti-inflation guard: the operator's gas slice can't exceed the actual gas cost (in tokens,
		// capped by MAX_GAS_REFUND_WEI) × the safety factor. Snapshot taken at entry (before the pull,
		// the dominant cost); X402_EXACT_OVERHEAD covers the post-snapshot split legs.
		uint256 effectiveGas = _computeRefundGas(initialGas, tokenPriceInWei, X402_EXACT_OVERHEAD);
		if (gasAmount > (effectiveGas * MAX_GAS_CLAIM_FACTOR_BPS) / FEE_DENOMINATOR) {
			revert GasClaimExceedsActual();
		}

		emit GasRefundProcessed(data.uuid, gasAmount);
		emit PaymentProcessed(data.uuid, data.from, data.to, data.tokenAddress, amounts);
	}

	// ====================================================================
	// x402 one-shot — exact-amount scheme
	// ====================================================================

	/// @notice Conventional-x402 (EIP-3009) one-shot payment. The payer signs a STANDARD
	///         `TransferWithAuthorization` sending `data.amount` to THIS contract — produced by
	///         any x402 client, no QBitFlow SDK. The backend quotes `data.amount = service +
	///         gasAmount`; the contract carves out `gasAmount` for the operator and splits the
	///         remainder (`amount - gasAmount`) into platform/org/referrer fees + merchant.
	/// @dev TRUSTED-MERCHANT PATH (by design). The EIP-3009 signature only binds `to = address(this)`
	///      and `value = data.amount`; the merchant (`data.to`), fee split, and `gasAmount` are
	///      operator-asserted (NOT user-signed). This is the inherent cost of staying compatible with
	///      a vanilla x402 SDK while doing the fee split on-chain — vanilla-SDK compatibility and
	///      merchant-trustlessness can't coexist on the EIP-3009-to-contract scheme. Integrators who
	///      need the merchant/fees bound to the user's signature MUST use `processTokenPayment`
	///      (Permit2 SignatureTransfer + witness), which is trustless and works for any ERC20.
	///      Manual gas accounting (no `gasRefund` modifier): the gas is funded entirely from
	///      `gasAmount` (a slice of the user-signed amount), not a separate pull. Replay is
	///      enforced by the token's EIP-3009 nonce map.
	function processX402PaymentExact(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		Eip3009Auth calldata auth,
		bytes32 requestHash,
		uint256 tokenPriceInWei
	) external override onlyOwner nonReentrant {
		uint256 initialGas = gasleft();

		// Pull the full user-signed amount into this contract. The payer's EIP-3009 signature
		// binds `to = address(this)` and `value = data.amount`; the token verifies both, so the
		// facilitator cannot redirect or change the amount.
		IERC3009(data.tokenAddress).transferWithAuthorization(
			data.from, address(this), data.amount,
			auth.validAfter, auth.validBefore, auth.nonce, auth.signature
		);

		_distributeX402(data, fees, gasAmount, requestHash);

		// Anti-inflation guard: the operator's claimed gas slice can't exceed the actual gas
		// cost (in tokens, capped by MAX_GAS_REFUND_WEI) × the safety factor. Snapshot is taken
		// after the dominant cost (the EIP-3009 pull); X402_EXACT_OVERHEAD covers the
		// post-snapshot distribution legs.

		// Computed once the distribution is done, so the gas slice is measured against the actual cost of the whole operation (pull + split). Reverts the entire tx if the operator tries to inflate the gas slice to swallow the merchant's payout.
		uint256 effectiveGas = _computeRefundGas(initialGas, tokenPriceInWei, X402_EXACT_OVERHEAD);
		if (gasAmount > (effectiveGas * MAX_GAS_CLAIM_FACTOR_BPS) / FEE_DENOMINATOR) {
			revert GasClaimExceedsActual();
		}
	}

	/// @notice Owner-only recovery: if the EIP-3009 authorization was front-run straight to the
	///         token, `data.amount` lands here without the split running (and the consumed nonce
	///         makes `processX402PaymentExact` revert). Distributes the funds the contract
	///         already holds, with the same split math. No pull, no gas guard (operator-only;
	///         the original gas is already spent).
	function rescueX402(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		bytes32 requestHash
	) external override onlyOwner nonReentrant {
		_distributeX402(data, fees, gasAmount, requestHash);
	}

	/// @dev Shared x402 distribution: carve out `gasAmount` for the operator, split the rest.
	///      `splitBase = amount - gasAmount`; fees are computed on `splitBase` (gas does NOT
	///      inflate the fee base). The four legs sum exactly to `data.amount`:
	///        owner ← platformFee + gasAmount; org ← orgFee; referrer ← referralFee;
	///        merchant ← splitBase - platformFee - orgFee - referralFee.
	function _distributeX402(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		bytes32 requestHash
	) internal {
		Amounts memory amounts = _splitAndPay(data, fees, gasAmount);

		emit GasRefundProcessed(data.uuid, gasAmount);
		emit X402PaymentProcessed(
			data.uuid, data.from, data.to, data.tokenAddress,
			amounts, gasAmount, requestHash
		);
	}

	/// @dev Carve out `gasAmount` for the operator and split the rest. Shared by `_distributeX402`
	///      (x402 one-shot) and the witness `processTokenPayment`. Assumes the funds are already in
	///      this contract. The four legs sum exactly to `data.amount`:
	///        owner ← platformFee + gasAmount; org ← orgFee; referrer ← referralFee;
	///        merchant ← splitBase - platformFee - orgFee - referralFee.
	function _splitAndPay(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount
	) internal returns (Amounts memory amounts) {
		if (data.to == address(0) || data.tokenAddress == address(0) || data.to == data.from) revert InvalidAddress();
		_validateFeeRecipients(data.to, fees.organizationFee, fees.referrerFee);

		if (gasAmount >= data.amount) revert InsufficientAllowance();

		// Do not take the gas slice into account when computing the fee split — the operator's gas slice is not part of the service amount, so it does not dilute the merchant's net or the org/referrer fees.
		uint256 splitBase = data.amount - gasAmount;

		// Fees on the service amount only. calculateFee reverts if splitBase == 0.
		amounts = calculateFee(splitBase, fees);

		IERC20 token = IERC20(data.tokenAddress);
		if (amounts.orgFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.organizationFee.organization, amounts.orgFeeAmount);
		}
		if (amounts.referralFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.referrerFee.referrer, amounts.referralFeeAmount);
		}
		SafeERC20.safeTransfer(token, owner, amounts.platformFeeAmount + gasAmount);
		SafeERC20.safeTransfer(token, data.to, amounts.merchantAmount);
	}

	// ====================================================================
	// Subscription — unified creation entry
	// ====================================================================

	function createSubscription(SubTerms calldata terms, uint256 tokenPriceInWei)
		external override onlyOwner nonReentrant
		gasRefund(
			tokenPriceInWei,
			terms.data.uuid,
			terms.data.from,
			terms.data.tokenAddress,
			terms.mode == SettleMode.Regular ? CREATE_REGULAR_OVERHEAD : CREATE_PAYG_OVERHEAD,
			false
		)
	{
		Data calldata data = terms.data;
		uint32 frequency = terms.frequency;
		SettleMode mode = terms.mode;
		OrganizationFee calldata organizationFee = terms.fees.organizationFee;
		ReferrerFee calldata referrerFee = terms.fees.referrerFee;

		if (frequency < MIN_FREQUENCY) revert InvalidFrequency();
		if (data.to == address(0) || data.tokenAddress == address(0) || data.to == data.from) revert InvalidAddress();
		if (terms.maxAmountPerCycle == 0) revert ZeroAmount();

		// Allowance must at least cover the max amount per cycle — ensures the first billing cycle can always be paid
		if (terms.permit2Data.permit.details.amount < terms.maxAmountPerCycle) revert AllowanceTooLow();

		// Regular mode: sessionSigner must be zero (Regular is operator-direct, no session key).
		if (mode == SettleMode.Regular && terms.sessionSigner != address(0)) revert InvalidAddress();
		// PAYG modes: nothing prevents sessionSigner == 0 (user signs receipts directly).

		if (referrerFee.feeBps > 0 && referrerFee.deadline <= block.timestamp) {
			revert InvalidReferrerDeadline();
		}

		if (referrerFee.feeBps > MAX_FEE_REFERRER_BPS) revert ReferrerFeePercentageTooHigh();
		
		_validateFeeRecipients(data.to, organizationFee, referrerFee);


		// Build the EIP-712 digest committing to the spend caps + structural terms.
		bytes32 digest = _validateSignature(
			abi.encode(
				CREATE_SUBSCRIPTION_TYPEHASH,
				data.to,
				data.tokenAddress,
				frequency,
				data.uuid,
				organizationFee.organization,
				referrerFee.referrer,
				referrerFee.feeBps,
				referrerFee.deadline,
				terms.sessionSigner,
				uint8(mode),
				terms.maxAmountPerCycle
			),
			data.from,
			terms.userSig
		);

		if (subscriptions[data.uuid].active) revert SubscriptionAlreadyExists();

		// Deploy the per-sub proxy and grant it Permit2 spending authority.
		address proxy = _ensureProxy(data.uuid);
		if (terms.permit2Data.permit.spender != proxy) revert InvalidProxy();
		QBitFlowProxy(proxy).reserve(terms.permit2Data.permit, data.from, terms.permit2Data.signature);

		// Initialize subscription state.
		Subscription storage s = subscriptions[data.uuid];
		s.signer = data.from;
		s.active = true;
		s.stopped = false;
		s.mode = mode;
		s.nextNonce = 0;
		s.nextPaymentDue = block.timestamp + frequency;
		s.maxAmountPerCycle = terms.maxAmountPerCycle;
		s.currentCycleUsed = 0;
		s.digest = digest;

		if (mode == SettleMode.Regular) {
			// Settle the first cycle immediately
			(Amounts memory amounts, uint256 remainingAllowance) =
				_settle(s, data, terms.fees, proxy);

			emit SubscriptionPaymentProcessed(
				data.uuid, data.from, data.tokenAddress,
				s.nextPaymentDue, amounts, remainingAllowance
			);
		} else {
			// X402 / MerchantX402: first bill happens at settle time (end of first period). Nothing else to do at create time, just emit the event.
		}

		emit SubscriptionCreated(
			data.uuid,
			data.from,
			data.to,
			data.tokenAddress,
			s.nextPaymentDue,
			terms.permit2Data.permit.details.amount, // initial Permit2 allowance
			frequency,
			organizationFee.organization,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			mode,
			terms.sessionSigner
		);
	}

	// ====================================================================
	// Settlement core (used by all 3 modes + rotation atomic settle)
	// ====================================================================

	/// @dev Verifies cap + per-cycle headroom, pulls funds via the per-sub proxy,
	///      distributes platform / org / referrer / merchant payouts, updates
	///      `currentCycleUsed`. Period advancement and nonce bookkeeping happen in
	///      the caller (mode-specific).
	function _settle(
		Subscription storage subscription,
		Data calldata data,
		Fee calldata fees,
		address proxy
	) internal returns (
		Amounts memory amounts,
		uint256 remainingAllowance
	) {
		if (data.amount == 0) revert ZeroAmount();

		// Reset per-cycle counter.
		subscription.currentCycleUsed = 0;

		// Enforce the per-cycle cap against the principal. We use strict-less-than (>= reverts)
		// so the gas refund check that follows in the modifier always has room — without strict
		// headroom, any positive refund would push the total over the cap and revert the tx.
		if (data.amount >= subscription.maxAmountPerCycle) {
			revert MaxAmountPerCycleExceeded();
		}

		amounts = calculateFee(data.amount, fees);

		IERC20 token = IERC20(data.tokenAddress);
		
		QBitFlowProxy(proxy).pull(data.tokenAddress, subscription.signer, address(this), data.amount);
		SafeERC20.safeTransfer(token, owner, amounts.platformFeeAmount);
		if (amounts.orgFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.organizationFee.organization, amounts.orgFeeAmount);
		}
		if (amounts.referralFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.referrerFee.referrer, amounts.referralFeeAmount);
		}
		SafeERC20.safeTransfer(token, data.to, amounts.merchantAmount);

		unchecked { subscription.currentCycleUsed += data.amount; }

		// Read remaining Permit2 allowance for off-chain reporting.
		(uint160 amt, , ) = IPermit2(PERMIT2_ADDRESS).allowance(subscription.signer, data.tokenAddress, proxy);
		remainingAllowance = uint256(amt);
	}

	/// @dev Memory variant of _settle for the rotation-atomic-settle path (passes an
	///      in-memory Data copy with the batch total). Differs from `_settle` in the cap
	///      accounting: it does NOT reset `currentCycleUsed` and checks the cap
	///      CUMULATIVELY. Combined with the rotation path not advancing `nextPaymentDue`,
	///      this means any number of rotate+atomic-settle calls within a period share a
	///      single `maxAmountPerCycle` ceiling — a merchant (or anyone) cannot mint fresh
	///      per-cycle headroom by rotating repeatedly.
	function _settleMem(
		Subscription storage subscription,
		Data memory data,
		Fee calldata fees,
		address proxy
	) internal returns (Amounts memory amounts, uint256 remainingAllowance) {
		if (data.amount == 0) revert ZeroAmount();

		// Cumulative cap (strict `>=` leaves headroom for the manual gas refund that the
		// rotation path performs afterwards).
		if (subscription.currentCycleUsed + data.amount >= subscription.maxAmountPerCycle) {
			revert MaxAmountPerCycleExceeded();
		}

		amounts = calculateFee(data.amount, fees);

		IERC20 token = IERC20(data.tokenAddress);

		QBitFlowProxy(proxy).pull(data.tokenAddress, subscription.signer, address(this), data.amount);
		SafeERC20.safeTransfer(token, owner, amounts.platformFeeAmount);
		if (amounts.orgFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.organizationFee.organization, amounts.orgFeeAmount);
		}
		if (amounts.referralFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.referrerFee.referrer, amounts.referralFeeAmount);
		}
		SafeERC20.safeTransfer(token, data.to, amounts.merchantAmount);

		unchecked { subscription.currentCycleUsed += data.amount; }

		(uint160 amt, , ) = IPermit2(PERMIT2_ADDRESS).allowance(subscription.signer, data.tokenAddress, proxy);
		remainingAllowance = uint256(amt);
	}

	// ====================================================================
	// Settlement — Regular mode
	// ====================================================================

	function executeSubscription(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, EXECUTE_OVERHEAD, false)
	{
		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.Regular) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert PaymentNotDueYet();

		// Regular subs commit `sessionSigner = address(0)` at creation.
		_verifySubscriptionDigest(subscription, data, frequency, fees.organizationFee, fees.referrerFee, address(0));

		address proxy = factory.predictProxy(data.uuid);
		(Amounts memory amounts, uint256 remainingAllowance) = _settle(subscription, data, fees, proxy);

		// Regular subs anchor on the previous due date — back-bills missed periods one at a time.
		unchecked { subscription.nextPaymentDue += frequency; }

		emit SubscriptionPaymentProcessed(
			data.uuid,
			subscription.signer,
			data.tokenAddress,
			subscription.nextPaymentDue,
			amounts,
			remainingAllowance
		);
	}

	// ====================================================================
	// Settlement — X402 batched
	// ====================================================================

	function settleX402Batch(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, SETTLE_X402_OVERHEAD, false)
	{
		_settleBatch(
			data, frequency, fees, sessionSigner, firstNonce, lastNonce, receiptsMerkleRoot,
			tokenPriceInWei, SettleMode.X402, STOPPED_CLOSE_X402_OVERHEAD
		);
	}

	// ====================================================================
	// Settlement — MerchantX402 batched (merchant-attested PAYG)
	// ====================================================================

	function settleMerchantX402Batch(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, SETTLE_MERCHANT_X402_OVERHEAD, false)
	{
		_settleBatch(
			data, frequency, fees, sessionSigner, firstNonce, lastNonce, receiptsMerkleRoot,
			tokenPriceInWei, SettleMode.MerchantX402, STOPPED_CLOSE_MERCHANT_X402_OVERHEAD
		);
	}

	/// @dev Shared body for the X402 / MerchantX402 batch settles — they differ only in the
	///      mode gate and the emitted event. Both submit a merkle-root commitment over an
	///      off-chain receipt set (user-signed receipts for X402, merchant-signed usage
	///      reports for MerchantX402). The root is events-only; on-chain authorization is the
	///      user-signed subscription digest + maxAmountPerCycle + Permit2 allowance + nonce.
	function _settleBatch(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		uint256 tokenPriceInWei,
		SettleMode expectedMode,
		uint32 stoppedCloseOverhead
	) internal {
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != expectedMode) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert PaymentNotDueYet();
		if (firstNonce < subscription.nextNonce || lastNonce < firstNonce) revert InvalidNonceRange();

		_verifySubscriptionDigest(subscription, data, frequency, fees.organizationFee, fees.referrerFee, sessionSigner);

		subscription.nextNonce = lastNonce + 1;

		address proxy = factory.predictProxy(data.uuid);
		(Amounts memory amounts, uint256 remainingAllowance) = _settle(subscription, data, fees, proxy);

		subscription.nextPaymentDue = block.timestamp + frequency;

		uint256 emittedRemaining = subscription.stopped ? 0 : remainingAllowance;
		if (expectedMode == SettleMode.X402) {
			emit X402BatchSettled(
				data.uuid, subscription.signer, data.tokenAddress,
				receiptsMerkleRoot, firstNonce, lastNonce,
				subscription.nextPaymentDue, amounts, emittedRemaining
			);
		} else {
			emit MerchantX402BatchSettled(
				data.uuid, subscription.signer, data.tokenAddress,
				receiptsMerkleRoot, firstNonce, lastNonce,
				subscription.nextPaymentDue, amounts, emittedRemaining
			);
		}

		if (subscription.stopped) {
			// Manual gas refund BEFORE deletion — the modifier's later _refundGas will hit
			// `!active` after deletion and return immediately.
			_refundGas(initialGas, tokenPriceInWei, data.uuid, subscription.signer, data.tokenAddress, stoppedCloseOverhead, false);
			delete(subscriptions[data.uuid]);
			emit SubscriptionCancelled(data.uuid);
		}
	}

	// ====================================================================
	// Session signer rotation
	// ====================================================================

	/// @dev Rebuild the create-subscription digest with `newSessionSigner` and store it.
	///      Extracted from `_rotate` to keep that function's stack shallow (viaIR).
	function _rewriteDigest(
		Subscription storage subscription,
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address newSessionSigner
	) internal {
		subscription.digest = _hashTypedDataV4(keccak256(abi.encode(
			CREATE_SUBSCRIPTION_TYPEHASH,
			data.to,
			data.tokenAddress,
			frequency,
			data.uuid,
			fees.organizationFee.organization,
			fees.referrerFee.referrer,
			fees.referrerFee.feeBps,
			fees.referrerFee.deadline,
			newSessionSigner,
			uint8(subscription.mode),
			subscription.maxAmountPerCycle
		)));
	}

	function rotateSessionSigner(
		bytes16 uuid,
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address oldSessionSigner,
		address newSessionSigner,
		uint256 nonce,
		Signature calldata userSig,
		RotateSettleArgs calldata settle,
		bool doAtomicSettle,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner {
		_rotate(
			RotateVars(uuid, frequency, oldSessionSigner, newSessionSigner, nonce, doAtomicSettle, tokenPriceInWei, SettleMode.X402),
			data, fees, userSig, settle
		);
	}

	function rotateMerchantSigner(
		bytes16 uuid,
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address oldSessionSigner,
		address newSessionSigner,
		uint256 nonce,
		Signature calldata merchantSig,
		RotateSettleArgs calldata settle,
		bool doAtomicSettle,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner {
		_rotate(
			RotateVars(uuid, frequency, oldSessionSigner, newSessionSigner, nonce, doAtomicSettle, tokenPriceInWei, SettleMode.MerchantX402),
			data, fees, merchantSig, settle
		);
	}

	/// @dev Scalar args for `_rotate`, bundled to keep the parameter count low (viaIR stack).
	struct RotateVars {
		bytes16 uuid;
		uint32 frequency;
		address oldSessionSigner;
		address newSessionSigner;
		uint256 nonce;
		bool doAtomicSettle;
		uint256 tokenPriceInWei;
		SettleMode expectedMode;
	}

	/// @dev Shared rotation body. Authority (who signs the rotation + the atomic-settle
	///      attestation) is the subscriber for X402 and the merchant (`data.to`) for
	///      MerchantX402. The atomic settle bypasses the period guard but does NOT roll the
	///      period: it neither advances `nextPaymentDue` nor resets the per-cycle counter
	///      (see `_settleMem`), so unlimited rotations can't bill past `maxAmountPerCycle`.
	function _rotate(
		RotateVars memory v,
		Data calldata data,
		Fee calldata fees,
		Signature calldata sig,
		RotateSettleArgs calldata settle
	) internal {
		// Manual gas refund (no modifier) because plain and atomic-settle paths have
		// very different off-body envelopes (cold vs warm Permit2 SLOADs).
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[v.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != v.expectedMode) revert WrongSettleMode();
		if (data.from != subscription.signer) revert InvalidSigner();

		// Authority owns the key being rotated: subscriber for X402, merchant for MerchantX402.
		address authority = v.expectedMode == SettleMode.X402 ? data.from : data.to;

		_verifySubscriptionDigest(subscription, data, v.frequency, fees.organizationFee, fees.referrerFee, v.oldSessionSigner);

		_consumeNonce(authority, v.nonce);
		_validateSignature(
			abi.encode(ROTATE_SESSION_SIGNER_TYPEHASH, v.uuid, v.newSessionSigner, v.nonce),
			authority, sig
		);

		if (v.doAtomicSettle) {
			if (settle.firstNonce < subscription.nextNonce || settle.lastNonce < settle.firstNonce) {
				revert InvalidNonceRange();
			}

			// Attestation REQUIRED — authorizes bypassing the period guard. Signed by the
			// authority (subscriber for X402, merchant for MerchantX402).
			bytes32 attDigest = _hashTypedDataV4(keccak256(abi.encode(
				BATCH_ATTESTATION_TYPEHASH,
				v.uuid, settle.firstNonce, settle.lastNonce, settle.amount, settle.merkleRoot
			)));
			if (!SignatureChecker.isValidSignatureNow(authority, attDigest, settle.attestation)) {
				revert UserAttestationInvalid();
			}

			subscription.nextNonce = settle.lastNonce + 1;

			Data memory settleData = Data({
				from: data.from,
				to: data.to,
				tokenAddress: data.tokenAddress,
				uuid: v.uuid,
				amount: settle.amount
			});

			address proxy = factory.predictProxy(v.uuid);
			// _settleMem accumulates against the current cycle's cap and does NOT reset it — back-to-back
			// rotations within a period share one `maxAmountPerCycle` ceiling.
			(Amounts memory amounts, uint256 remainingAllowance) = _settleMem(subscription, settleData, fees, proxy);

			// Advance the period from now. Combined with the cumulative (non-reset) cap above, this
			// caps total billing at `maxAmountPerCycle` per `frequency` window even across a period
			// boundary: a normal settle can't fire right after this rotation (it's gated until the new
			// due), closing the prior ~2× cap leak (relevant to MerchantX402, where the merchant signs
			// the attestation). The accrued usage was billed here, so the shifted next-due is not a loss.
			unchecked { subscription.nextPaymentDue = block.timestamp + v.frequency; }

			uint256 emittedRemaining = subscription.stopped ? 0 : remainingAllowance;
			if (v.expectedMode == SettleMode.X402) {
				emit X402BatchSettled(
					v.uuid, subscription.signer, data.tokenAddress,
					settle.merkleRoot, settle.firstNonce, settle.lastNonce,
					subscription.nextPaymentDue, amounts, emittedRemaining
				);
			} else {
				emit MerchantX402BatchSettled(
					v.uuid, subscription.signer, data.tokenAddress,
					settle.merkleRoot, settle.firstNonce, settle.lastNonce,
					subscription.nextPaymentDue, amounts, emittedRemaining
				);
			}

			if (subscription.stopped) {
				_refundGas(initialGas, v.tokenPriceInWei, v.uuid, subscription.signer, data.tokenAddress, STOPPED_CLOSE_ROTATE_OVERHEAD, false);
				delete(subscriptions[v.uuid]);
				emit SubscriptionCancelled(v.uuid);
				return;
			}
		}

		// Recompute the NEW digest with the new signer and write to storage.
		_rewriteDigest(subscription, data, v.frequency, fees, v.newSessionSigner);

		emit SessionSignerRotated(v.uuid, v.oldSessionSigner, v.newSessionSigner, v.doAtomicSettle);

		// Manual gas refund — overhead differs by branch (warm vs cold Permit2 SLOADs).
		uint32 overhead = v.doAtomicSettle ? ROTATE_ATOMIC_OVERHEAD : ROTATE_PLAIN_OVERHEAD;
		_refundGas(initialGas, v.tokenPriceInWei, v.uuid, subscription.signer, data.tokenAddress, overhead, false);
	}

	// ====================================================================
	// Cancellation
	// ====================================================================

	function cancelSubscription(bytes16 uuid, Signature calldata signature) external override nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) return;

		// Regular only. PAYG (X402 / MerchantX402) subs must route through
		// `cancelPayAsYouGoSubscription`; without this guard a PAYG subscriber could delete the sub
		// before `nextPaymentDue` and escape the final-period accrued bill.
		if (subscription.mode != SettleMode.Regular) revert WrongSettleMode();

		_validateSignature(
			abi.encode(CANCEL_SUBSCRIPTION_TYPEHASH, uuid),
			subscription.signer, signature
		);

		if (block.timestamp >= subscription.nextPaymentDue) revert CannotCancelOverdue();

		delete(subscriptions[uuid]);
		emit SubscriptionCancelled(uuid);
	}

	function cancelPayAsYouGoSubscription(bytes16 uuid, Signature calldata signature) external override nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active || subscription.stopped) return;

		// PAYG only. A Regular sub must route through `cancelSubscription` (matches Solana).
		if (subscription.mode == SettleMode.Regular) revert WrongSettleMode();

		_validateSignature(
			abi.encode(CANCEL_SUBSCRIPTION_TYPEHASH, uuid),
			subscription.signer, signature
		);

		// Payg: since billing happens at the end of the billing period, cancelling means "mark as stopped". One last billing happens at the end of the current period, and this effectively deletes the subscription after that
		subscription.stopped = true;
		emit SubscriptionStopped(uuid);
	}

	function forceCancelSubscription(bytes16 uuid) external override onlyOwner nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) return;

		delete(subscriptions[uuid]);
		emit SubscriptionForceCancelled(uuid);
	}

	// ====================================================================
	// updateMaxAmountPerCycle (increase up to 3x, decrease floored at currentCycleUsed)
	// ====================================================================

	/// @notice Update the per-cycle cap for `uuid`. Increase capped at 3x current
	///         (phishing guard); decrease floored strictly above `currentCycleUsed`.
	/// @dev DECREASE EDGE CASE — backend responsibility. The check
	///      `newMaxAmountPerCycle > subscription.currentCycleUsed` does NOT account
	///      for the in-flight gas refund that the `gasRefund` modifier will add to
	///      `currentCycleUsed` AFTER this function body returns. If the new cap is
	///      sized too close to `currentCycleUsed`, the modifier's later check
	///      (`currentCycleUsed + gasRefundInTokens > maxAmountPerCycle`) will revert
	///      the WHOLE tx — the cap change is rolled back too. Function is `onlyOwner`,
	///      so the backend is responsible for sizing the new cap with enough headroom
	///      to absorb the per-cycle gas refund. As a guideline, `newMaxAmountPerCycle`
	///      should be at least `currentCycleUsed + 2 * expected_gas_refund_tokens`
	///      to comfortably cover the in-flight refund + a normal-load settle next cycle.
	function updateMaxAmountPerCycle(
		Data calldata data,
		uint32 frequency,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		uint256 newMaxAmountPerCycle,
		uint256 nonce,
		Signature calldata signature,
		uint256 tokenPriceInWei
	) external override onlyOwner nonReentrant
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, UPDATE_MAX_OVERHEAD, true)
	{
		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (data.from != subscription.signer) revert InvalidSigner();

		// Verify caller-supplied structural fields against the OLD digest (proves they
		// match what was originally signed). Uses subscription.maxAmountPerCycle = OLD cap.
		_verifySubscriptionDigest(subscription, data, frequency, organizationFee, referrerFee, sessionSigner);

		_consumeNonce(subscription.signer, nonce);

		_validateSignature(
			abi.encode(UPDATE_MAX_AMOUNT_TYPEHASH, data.uuid, newMaxAmountPerCycle, nonce),
			subscription.signer, signature
		);

		if (newMaxAmountPerCycle == subscription.maxAmountPerCycle) revert NoChange();

		if (newMaxAmountPerCycle > subscription.maxAmountPerCycle) {
			// Bounded raise (phishing guard).
			uint256 maxAllowed = (uint256(subscription.maxAmountPerCycle) * MAX_INCREASE_FACTOR_BPS) / FEE_DENOMINATOR;
			if (newMaxAmountPerCycle > maxAllowed) revert MaxIncreaseExceeded();
		} else {
			// Decrease: floor at current cycle's already-billed amount so this tx's gas refund
			// doesn't blow the cap. Below that, the modifier would revert MaxAmountPerCycleExceeded.
			if (newMaxAmountPerCycle <= subscription.currentCycleUsed) revert MaxBelowCurrentCycle();
		}

		// Atomically: update the storage cap AND rewrite the digest to bind the new cap.
		// This keeps `_verifySubscriptionDigest` honest at every future settle — the
		// digest hash includes `subscription.maxAmountPerCycle`, which now reflects the
		// new value, and the stored digest matches.
		subscription.maxAmountPerCycle = newMaxAmountPerCycle;
		subscription.digest = _hashTypedDataV4(keccak256(abi.encode(
			CREATE_SUBSCRIPTION_TYPEHASH,
			data.to,
			data.tokenAddress,
			frequency,
			data.uuid,
			organizationFee.organization,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			sessionSigner,
			uint8(subscription.mode),
			newMaxAmountPerCycle
		)));

		emit MaxAmountPerCycleUpdated(data.uuid, newMaxAmountPerCycle);
	}

	// ====================================================================
	// extendAllowance (replaces v1's increaseAllowance)
	// ====================================================================

	/// @notice Extend the per-sub proxy's Permit2 allowance. The new amount fully
	///         REPLACES the current Permit2 allowance for `(user, token, proxy)`.
	/// @dev TOKEN-MISMATCH CAVEAT — backend responsibility. This function does NOT
	///      verify that `permit2Data.permit.details.token` matches the subscription's
	///      actual token (the sub's token is not stored on-chain; it's bound in the
	///      sub's digest only). If the backend submits a `permit2Data` for the wrong
	///      token, the user's Permit2 sig is consumed against the wrong (token, proxy)
	///      slot, and the new allowance is unreachable (settle paths use the sub's
	///      digest-bound token, never this one). The wrong-token allowance sits idle.
	///      Not exploitable (proxy can't be triggered for a non-sub token), but the
	///      user's signature is wasted. Function is `onlyOwner`, so the backend is
	///      responsible for constructing `permit2Data` with the correct token.
	function extendAllowance(
		bytes16 uuid,
		Permit2Data calldata permit2Data,
		uint256 tokenPriceInWei
	) external override onlyOwner nonReentrant
		gasRefund(tokenPriceInWei, uuid, subscriptions[uuid].signer, permit2Data.permit.details.token, EXTEND_OVERHEAD, true)
	{
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) revert SubscriptionNotActive();

		address proxy = factory.predictProxy(uuid);
		if (permit2Data.permit.spender != proxy) revert InvalidProxy();

		// Validate the allowance: cannot be lower than the current allowance; and cannot be lower than one period's worth of charges (maxAmountPerCycle) to prevent underfunding + failed settles.
		(uint160 currentAllowance, , ) = IPermit2(PERMIT2_ADDRESS).allowance(subscription.signer, permit2Data.permit.details.token, proxy);
		if (permit2Data.permit.details.amount <= currentAllowance) revert AllowanceTooLow();
		if (permit2Data.permit.details.amount < subscription.maxAmountPerCycle) revert AllowanceTooLow();


		QBitFlowProxy(proxy).reserve(permit2Data.permit, subscription.signer, permit2Data.signature);

		emit AllowanceExtended(uuid, permit2Data.permit.details.amount, permit2Data.permit.details.expiration);
	}

	// ====================================================================
	// Views
	// ====================================================================

	function getSubscription(bytes16 uuid) external view override returns (Subscription memory) {
		return subscriptions[uuid];
	}

	function getNextNonce(bytes16 uuid) external view override returns (uint64) {
		return subscriptions[uuid].nextNonce;
	}

	function getProxyAddress(bytes16 uuid) external view override returns (address) {
		return factory.predictProxy(uuid);
	}
}
