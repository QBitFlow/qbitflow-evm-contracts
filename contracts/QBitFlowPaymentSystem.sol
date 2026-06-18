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
	// uint32 private constant MIN_FREQUENCY = 1 hours;           // drain-rate cap floor
	uint32 private constant MIN_FREQUENCY = 60;           // drain-rate cap floor
	uint16 private constant MIN_FEE_FOR_CONTRACT_BPS = 50;     // 0.5% min platform fee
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
	// less overhead needed); PAYG (X402/MerchantReport) skips the initial bill (less body gas,
	// more overhead needed).
	uint32 private constant CREATE_REGULAR_OVERHEAD = 12_000;   // createSubscription (Regular)
	uint32 private constant CREATE_PAYG_OVERHEAD = 74_000;      // createSubscription (X402/MerchantReport)
	uint32 private constant EXECUTE_OVERHEAD = 0;               // executeSubscription
	uint32 private constant SETTLE_X402_OVERHEAD = 4_000;       // settleX402Batch
	uint32 private constant SETTLE_REPORT_OVERHEAD = 6_500;     // settleMerchantReport
	uint32 private constant UPDATE_MAX_OVERHEAD = 58_000;       // updateMaxAmountPerCycle (digest re-hash + nonce)
	uint32 private constant EXTEND_OVERHEAD = 44_000;           // extendAllowance (Permit2 sig consume)
	uint32 private constant ROTATE_PLAIN_OVERHEAD = 59_500;     // rotateSessionSigner (plain)
	uint32 private constant ROTATE_ATOMIC_OVERHEAD = 8_000;     // rotateSessionSigner (atomic settle, warm Permit2 slots)
	uint32 private constant STOPPED_CLOSE_X402_OVERHEAD = 170_000;       // manual refund in x402 final-billing
	uint32 private constant STOPPED_CLOSE_REPORT_OVERHEAD = 160_000;     // manual refund in MerchantReport final-billing
	uint32 private constant STOPPED_CLOSE_ROTATE_OVERHEAD = 190_000;     // manual refund in rotateSessionSigner stopped close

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
		"processPayment(address merchant,bytes16 uuid,uint256 value,uint256 deadline,uint16 platformFeeBps,address organization,uint16 organizationFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline)"
	);

	// createSubscription: signed by the subscriber. Binds referrer + sessionSigner + mode
	// AND the spending caps (maxAmountPerCycle) — v2 fix: v1 omitted the cap from the digest.
	bytes32 private constant CREATE_SUBSCRIPTION_TYPEHASH = keccak256(
		"createSubscription(address merchant,address tokenAddress,uint32 frequency,bytes16 uuid,address organization,address referrer,uint16 referrerBps,uint256 referrerDeadline,address sessionSigner,uint8 mode,uint256 maxAmountPerCycle)"
	);

	bytes32 private constant CANCEL_SUBSCRIPTION_TYPEHASH = keccak256(
		"cancelSubscription(bytes16 uuid)"
	);

	bytes32 private constant UPDATE_MAX_AMOUNT_TYPEHASH = keccak256(
		"updateMaxAmountPerCycle(bytes16 uuid,uint256 newMaxAmountPerCycle,uint256 nonce)"
	);

	bytes32 private constant UPDATE_OWNER_TYPEHASH = keccak256(
		"updateOwner(address newOwner,uint256 nonce)"
	);

	bytes32 private constant UPDATE_COSIGNER_TYPEHASH = keccak256(
		"updateCosigner(address newCosigner,uint256 nonce)"
	);

	bytes32 private constant BATCH_ATTESTATION_TYPEHASH = keccak256(
		"BatchAttestation(bytes16 uuid,uint64 firstNonce,uint64 lastNonce,uint256 totalAmount,bytes32 receiptsMerkleRoot)"
	);

	bytes32 private constant USAGE_REPORT_TYPEHASH = keccak256(
		"UsageReport(bytes16 uuid,uint64 nonce,uint64 expiry,uint256 amount,bytes32 dataHash)"
	);

	bytes32 private constant ROTATE_SESSION_SIGNER_TYPEHASH = keccak256(
		"rotateSessionSigner(bytes16 uuid,address newSessionSigner,uint256 nonce)"
	);

	// x402 one-shot payment receipt — bound to the Permit2 PermitTransferFrom sig via
	// the witness pattern. Binds destination + amount + fee config + requestHash so the
	// facilitator can't modify any of them after the user signs.
	bytes32 private constant X402_RECEIPT_TYPEHASH = keccak256(
		"X402Receipt(bytes16 uuid,address to,address tokenAddress,uint256 amount,uint16 feeBps,address organization,uint16 orgFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline,bytes32 requestHash)"
	);

	// Permit2 witnessTypeString format:
	//   "<WitnessTypeName> witness)<dependencies-in-alphabetical-order>"
	// Per EIP-712, when multiple struct types are referenced, their definitions must be
	// listed in alphabetical order. Here: TokenPermissions (T) BEFORE X402Receipt (X).
	// SDKs producing Permit2 sigs via `signTypedData` enforce this sort and will produce
	// mismatched hashes if the contract's string disagrees with the SDK's ordering.
	string private constant X402_WITNESS_TYPE_STRING =
		"X402Receipt witness)TokenPermissions(address token,uint256 amount)X402Receipt(bytes16 uuid,address to,address tokenAddress,uint256 amount,uint16 feeBps,address organization,uint16 orgFeeBps,address referrer,uint16 referrerBps,uint256 referrerDeadline,bytes32 requestHash)";

	// processX402PaymentExact uses manual gas accounting (no modifier wrapping) — see
	// the function body for why. This constant fills the off-body envelope, which is
	// larger than usual because the gasleft() snapshot is taken BEFORE the 4 safeTransfer
	// distribution legs + 2 emits + nonReentrant epilogue (all of which run AFTER refund
	// computation). Tune via the gas-refund harness.
	uint32 private constant X402_EXACT_OVERHEAD = 30_000;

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
		bool forSubscription,
		uint32 overhead,
		bool bestEffort
	) {
		uint256 initialGas = gasleft();
		_;
		_refundGas(initialGas, tokenPriceInWei, uuid, signer, token, forSubscription, overhead, bestEffort);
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

	function withdrawFromContract(address token, uint256 amount) external onlyOwner {
		SafeERC20.safeTransfer(IERC20(token), owner, amount);
	}

	function _ensureUint160(uint256 value) internal pure returns (uint160) {
		if (value > type(uint160).max) revert Overflow();
		return uint160(value);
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
	function _refundGas(
		uint256 initialGas,
		uint256 tokenPriceInWei,
		bytes16 uuid,
		address signer,
		address token,
		bool forSubscription,
		uint32 overhead,
		bool bestEffort
	) internal returns (uint256) {
		uint256 gasRefundInTokens = _computeRefundGas(initialGas, tokenPriceInWei, overhead);

		if (forSubscription) {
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
		} else {
			// One-time payment path: QBitFlow itself is the Permit2 spender (no proxy
			// needed for one-shot transfers — proxies only exist for subscriptions where
			// per-sub allowance isolation matters).
			uint160 castGasRefundInTokens = _ensureUint160(gasRefundInTokens);

			IPermit2(PERMIT2_ADDRESS).transferFrom(signer, owner, castGasRefundInTokens, token);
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

		if (platformFeeBps < MIN_FEE_FOR_CONTRACT_BPS) platformFeeBps = MIN_FEE_FOR_CONTRACT_BPS;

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
	///      maxAmountPerCycle (v2 fix).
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

	function processTokenPayment(
		Data calldata data,
		Fee calldata fees,
		Permit2Data calldata permit2Data,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, false, 0, false)
	{
		if (data.to == address(0) || data.tokenAddress == address(0) || data.to == data.from) revert InvalidAddress();

		_validateFeeRecipients(data.to, fees.organizationFee, fees.referrerFee);


		Amounts memory amounts = calculateFee(data.amount, fees);

		// No proxy needed for one-time payments — QBitFlow is the Permit2 spender directly.
		// (Proxies only exist for subscriptions, where per-sub allowance isolation matters
		// because multiple concurrent subs can share a (user, token) pair.)
		if (permit2Data.permit.spender != address(this)) revert InvalidProxy();
		IPermit2(PERMIT2_ADDRESS).permit(data.from, permit2Data.permit, permit2Data.signature);

		IERC20 token = IERC20(data.tokenAddress);

		IPermit2(PERMIT2_ADDRESS).transferFrom(data.from, address(this), _ensureUint160(data.amount), data.tokenAddress);


		// Distribute fees to platform owner, organization and referrer (if applicable), then the remainder to the merchant.
		SafeERC20.safeTransfer(token, owner, amounts.platformFeeAmount);

		if (amounts.orgFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.organizationFee.organization, amounts.orgFeeAmount);
		}
		if (amounts.referralFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.referrerFee.referrer, amounts.referralFeeAmount);
		}
		SafeERC20.safeTransfer(token, data.to, amounts.merchantAmount);

		emit PaymentProcessed(data.uuid, data.from, data.to, data.tokenAddress, amounts);
	}

	// ====================================================================
	// x402 one-shot — exact-amount scheme
	// ====================================================================

	/// @dev Manual gas accounting (no `gasRefund` modifier) because:
	///   - The Permit2 sig is SignatureTransfer (one-shot), so we can't do a separate
	///     transferFrom for the gas refund — the nonce is consumed by the first pull.
	///   - Solution: roll the gas refund into the principal. The user signs ONE amount
	///     that covers (merchant payout + platform/org/referrer fees + operator's gas).
	///     The witness binds the fee structure, so the user knows exactly the breakdown
	///     they're authorizing.
	function processX402PaymentExact(
		Data calldata data,
		Fee calldata fees,
		X402PaymentAuth calldata auth,
		uint256 tokenPriceInWei
	) external override onlyOwner nonReentrant {
		uint256 initialGas = gasleft();

		if (data.to == address(0) || data.tokenAddress == address(0) || data.to == data.from) revert InvalidAddress();
		_validateFeeRecipients(data.to, fees.organizationFee, fees.referrerFee);

		// Permit2 amount MUST equal the user-asserted total — strict "exact" semantics.
		if (auth.permit.permitted.token != data.tokenAddress) revert InvalidAddress();
		if (auth.permit.permitted.amount != data.amount) revert AmountMismatch();

		Amounts memory amounts = calculateFee(data.amount, fees);

		// Witness pattern: bind destination + amount + fee config + requestHash into
		// the user's Permit2 signature. Facilitator can't change any of these post-sig.
		bytes32 witness = keccak256(abi.encode(
			X402_RECEIPT_TYPEHASH,
			data.uuid,
			data.to,
			data.tokenAddress,
			data.amount,
			fees.platformFeeBps,
			fees.organizationFee.organization,
			fees.organizationFee.feeBps,
			fees.referrerFee.referrer,
			fees.referrerFee.feeBps,
			fees.referrerFee.deadline,
			auth.requestHash
		));

		// Pull the full signed amount to QBitFlow via Permit2.permitWitnessTransferFrom.
		// Permit2 verifies the user's sig against the witness; mismatched fee config /
		// destination / requestHash → sig verification fails.
		IPermit2(PERMIT2_ADDRESS).permitWitnessTransferFrom(
			auth.permit,
			IPermit2.SignatureTransferDetails({ to: address(this), requestedAmount: data.amount }),
			data.from,
			witness,
			X402_WITNESS_TYPE_STRING,
			auth.signature
		);

		IERC20 token = IERC20(data.tokenAddress);

		// Org + referrer transfers happen BEFORE the gas-refund snapshot — their gas is
		// captured by `initialGas - gasleft()` inside `_computeRefundGas`. This keeps the
		// post-snapshot work fixed (owner + merchant transfers + emits), so a single
		// `X402_EXACT_OVERHEAD` constant covers BOTH "platform-only" and "with-extras"
		// configurations within the gas-refund ratio envelope.
		if (amounts.orgFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.organizationFee.organization, amounts.orgFeeAmount);
		}
		if (amounts.referralFeeAmount > 0) {
			SafeERC20.safeTransfer(token, fees.referrerFee.referrer, amounts.referralFeeAmount);
		}

		// Gas refund (manual): `tx.gasprice * gasUsed` converted to tokens, capped by
		// MAX_GAS_REFUND_WEI. Funded from the user's already-pulled amount (not a
		// separate transfer).
		uint256 gasRefundInTokens = _computeRefundGas(initialGas, tokenPriceInWei, X402_EXACT_OVERHEAD);

		// Merchant must receive a positive amount after fees + gas refund.
		uint256 totalDeductions = amounts.platformFeeAmount + amounts.orgFeeAmount + amounts.referralFeeAmount + gasRefundInTokens;
		if (data.amount <= totalDeductions) revert InsufficientAllowance();
		uint256 merchantAmount = data.amount - totalDeductions;

		// Owner + merchant transfers happen AFTER the snapshot — covered by overhead constant.
		SafeERC20.safeTransfer(token, owner, amounts.platformFeeAmount + gasRefundInTokens);
		SafeERC20.safeTransfer(token, data.to, merchantAmount);

		emit GasRefundProcessed(data.uuid, gasRefundInTokens);
		emit X402PaymentProcessed(
			data.uuid, data.from, data.to, data.tokenAddress,
			amounts, gasRefundInTokens, auth.requestHash
		);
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
			true,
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

		_validateFeeRecipients(data.to, organizationFee, referrerFee);

		if (referrerFee.feeBps > 0 && referrerFee.deadline <= block.timestamp) {
			revert InvalidReferrerDeadline();
		}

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
			// X402 / MerchantReport: first bill happens at settle time (end of first period). Nothing else to do at create time, just emit the event.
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
	///      in-memory Data copy with the batch total). Identical logic otherwise.
	function _settleMem(
		Subscription storage subscription,
		Data memory data,
		Fee calldata fees,
		address proxy
	) internal returns (Amounts memory amounts, uint256 remainingAllowance) {
		if (data.amount == 0) revert ZeroAmount();

		subscription.currentCycleUsed = 0;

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
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, EXECUTE_OVERHEAD, false)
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
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, SETTLE_X402_OVERHEAD, false)
	{
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.X402) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert PaymentNotDueYet();
		if (firstNonce < subscription.nextNonce || lastNonce < firstNonce) revert InvalidNonceRange();

		_verifySubscriptionDigest(subscription, data, frequency, fees.organizationFee, fees.referrerFee, sessionSigner);

		subscription.nextNonce = lastNonce + 1;

		address proxy = factory.predictProxy(data.uuid);
		(Amounts memory amounts, uint256 remainingAllowance) = _settle(subscription, data, fees, proxy);

		subscription.nextPaymentDue = block.timestamp + frequency;

		uint256 emittedRemaining = subscription.stopped ? 0 : remainingAllowance;
		emit X402BatchSettled(
			data.uuid, subscription.signer, data.tokenAddress,
			receiptsMerkleRoot, firstNonce, lastNonce, 
			subscription.nextPaymentDue, amounts, emittedRemaining
		);

		if (subscription.stopped) {
			// Manual gas refund BEFORE deletion — the modifier's later _refundGas will hit
			// `!active` after deletion and return immediately.
			_refundGas(initialGas, tokenPriceInWei, data.uuid, subscription.signer, data.tokenAddress, true, STOPPED_CLOSE_X402_OVERHEAD, false);
			delete(subscriptions[data.uuid]);
			emit SubscriptionCancelled(data.uuid);
		}
	}

	// ====================================================================
	// Settlement — MerchantReport
	// ====================================================================

	function settleMerchantReport(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		UsageReport calldata report,
		bytes calldata merchantSig,
		uint256 tokenPriceInWei
	) external override nonReentrant onlyOwner
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, SETTLE_REPORT_OVERHEAD, false)
	{
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.MerchantReport) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert PaymentNotDueYet();
		if (data.from != subscription.signer) revert InvalidSigner();

		_verifySubscriptionDigest(subscription, data, frequency, fees.organizationFee, fees.referrerFee, sessionSigner);

		// Report integrity
		if (report.uuid != data.uuid) revert AmountMismatch();
		if (report.amount != data.amount) revert AmountMismatch();
		if (report.nonce < subscription.nextNonce) revert InvalidNonceRange();
		if (block.timestamp > report.expiry) revert PayloadExpired();

		// Merchant signature — EOA (ECDSA) + EIP-1271 (smart accounts).
		bytes32 reportDigest = _hashTypedDataV4(keccak256(abi.encode(
			USAGE_REPORT_TYPEHASH,
			report.uuid, report.nonce, report.expiry, report.amount, report.dataHash
		)));
		if (!SignatureChecker.isValidSignatureNow(data.to, reportDigest, merchantSig)) {
			revert MerchantSignatureInvalid();
		}

		subscription.nextNonce = report.nonce + 1;

		address proxy = factory.predictProxy(data.uuid);
		(Amounts memory amounts, uint256 remainingAllowance) = _settle(subscription, data, fees, proxy);

		subscription.nextPaymentDue = block.timestamp + frequency;

		uint256 emittedRemaining = subscription.stopped ? 0 : remainingAllowance;
		emit MerchantReportSettled(
			data.uuid, subscription.signer, data.tokenAddress,
			report.nonce, report.expiry, report.dataHash,
			subscription.nextPaymentDue, amounts, emittedRemaining
		);

		if (subscription.stopped) {
			_refundGas(initialGas, tokenPriceInWei, data.uuid, subscription.signer, data.tokenAddress, true, STOPPED_CLOSE_REPORT_OVERHEAD, false);
			delete(subscriptions[data.uuid]);
			emit SubscriptionCancelled(data.uuid);
		}
	}

	// ====================================================================
	// Session signer rotation
	// ====================================================================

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
		// Manual gas refund (no modifier) because plain and atomic-settle paths have
		// very different off-body envelopes (cold vs warm Permit2 SLOADs).
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (data.from != subscription.signer) revert InvalidSigner();

		_verifySubscriptionDigest(subscription, data, frequency, fees.organizationFee, fees.referrerFee, oldSessionSigner);

		_consumeNonce(data.from, nonce);
		_validateSignature(
			abi.encode(ROTATE_SESSION_SIGNER_TYPEHASH, uuid, newSessionSigner, nonce),
			data.from, userSig
		);

		if (doAtomicSettle) {
			if (subscription.mode != SettleMode.X402) revert WrongSettleMode();
			if (settle.firstNonce < subscription.nextNonce || settle.lastNonce < settle.firstNonce) {
				revert InvalidNonceRange();
			}

			// User attestation REQUIRED — authorizes bypassing the period guard.
			bytes32 attDigest = _hashTypedDataV4(keccak256(abi.encode(
				BATCH_ATTESTATION_TYPEHASH,
				uuid, settle.firstNonce, settle.lastNonce, settle.amount, settle.merkleRoot
			)));
			if (!SignatureChecker.isValidSignatureNow(subscription.signer, attDigest, settle.userAttestation)) {
				revert UserAttestationInvalid();
			}

			subscription.nextNonce = settle.lastNonce + 1;

			Data memory settleData = Data({
				from: data.from,
				to: data.to,
				tokenAddress: data.tokenAddress,
				uuid: uuid,
				amount: settle.amount
			});

			address proxy = factory.predictProxy(uuid);
			(Amounts memory amounts, uint256 remainingAllowance) = _settleMem(subscription, settleData, fees, proxy);
			subscription.nextPaymentDue = block.timestamp + frequency;

			uint256 emittedRemaining = subscription.stopped ? 0 : remainingAllowance;
			emit X402BatchSettled(
				uuid, subscription.signer, data.tokenAddress,
				settle.merkleRoot, settle.firstNonce, settle.lastNonce, 
				subscription.nextPaymentDue, amounts, emittedRemaining
			);

			if (subscription.stopped) {
				_refundGas(initialGas, tokenPriceInWei, uuid, subscription.signer, data.tokenAddress, true, STOPPED_CLOSE_ROTATE_OVERHEAD, false);
				delete(subscriptions[uuid]);
				emit SubscriptionCancelled(uuid);
				return;
			}
		}

		// Recompute the NEW digest with the new signer and write to storage.
		bytes32 newDigest = _hashTypedDataV4(keccak256(abi.encode(
			CREATE_SUBSCRIPTION_TYPEHASH,
			data.to,
			data.tokenAddress,
			frequency,
			uuid,
			fees.organizationFee.organization,
			fees.referrerFee.referrer,
			fees.referrerFee.feeBps,
			fees.referrerFee.deadline,
			newSessionSigner,
			uint8(subscription.mode),
			subscription.maxAmountPerCycle
		)));
		subscription.digest = newDigest;

		emit SessionSignerRotated(uuid, oldSessionSigner, newSessionSigner, doAtomicSettle);

		// Manual gas refund — overhead differs by branch (warm vs cold Permit2 SLOADs).
		uint32 overhead = doAtomicSettle ? ROTATE_ATOMIC_OVERHEAD : ROTATE_PLAIN_OVERHEAD;
		_refundGas(initialGas, tokenPriceInWei, uuid, subscription.signer, data.tokenAddress, true, overhead, false);
	}

	// ====================================================================
	// Cancellation
	// ====================================================================

	function cancelSubscription(bytes16 uuid, Signature calldata signature) external override nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) return;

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
		gasRefund(tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, UPDATE_MAX_OVERHEAD, true)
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
		gasRefund(tokenPriceInWei, uuid, subscriptions[uuid].signer, permit2Data.permit.details.token, true, EXTEND_OVERHEAD, true)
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
