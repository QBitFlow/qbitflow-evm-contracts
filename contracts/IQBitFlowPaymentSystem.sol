// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

import { IPermit2 } from "./interfaces/IPermit2.sol";

/**
 * @title IQBitFlowPaymentSystem (v2)
 * @notice Interface for the QBitFlow EVM v2 payment / subscription contract.
 *         v2 retains all v1 product surface (one-time payments in ETH + ERC20,
 *         all three SettleModes, session-signer rotation, fee splits,
 *         owner/cosigner two-key rotation) and lifts the architecture to:
 *           - per-subscription proxies (CREATE2 from uuid) for strict allowance isolation
 *           - uniform Permit2 routing for all ERC20 transfers (any ERC20, ERC2612 or not)
 *           - `maxAmountPerCycle` committed to the user-signed digest (closes v1 trust gap)
 *           - per-cycle accounting via `currentCycleUsed` (replaces `currentPaymentAmount`)
 *           - `tx.gasprice` for the gas refund (replaces operator-supplied gasPrice)
 *           - per-sub allowance extension via `extendAllowance` (replaces `increaseAllowance`)
 *           - both increase + decrease for `updateMaxAmountPerCycle` (was increase-only)
 * @author QBitFlow Team
 */
interface IQBitFlowPaymentSystem {

	/// @dev Mode of settlement, bound to a subscription at creation. Immutable.
	///      MerchantX402 is merchant-attested PAYG: same batch machinery as X402, but the
	///      merkle leaves are merchant-signed usage reports (the `sessionSigner` is the
	///      merchant's key). Rotation of that key is merchant-authorized.
	enum SettleMode { Regular, X402, MerchantX402 }

	//////////////////// Errors \\\\\\\\\\\\\\\\\\\\

	/// @dev User-signed EIP-712 signature failed verification.
	error InvalidSignature();

	/// @dev `data.from` (or another address argument) is zero or otherwise invalid.
	error InvalidAddress();

	/// @dev Amount is zero where a positive value is required.
	error ZeroAmount();

	/// @dev Platform / org / referrer fee BPS exceeds its respective cap.
	error InvalidFeePercentage();

	/// @dev Token transfer failed mid-flow. `reason` carries a short context tag.
	error TransferFailed(string reason);

	/// @dev Subscription is not in the `active` state (cancelled, never existed, or stopped+final-billed).
	error SubscriptionNotActive();

	/// @dev A sub already exists for this uuid (no overwrites).
	error SubscriptionAlreadyExists();

	/// @dev `block.timestamp < subscription.nextPaymentDue` — period not yet open for settlement.
	error PaymentNotDueYet();

	/// @dev `frequency < MIN_FREQUENCY`. Drain-rate cap floor.
	error InvalidFrequency();

	/// @dev Permit2 / proxy allowance is insufficient for the attempted pull.
	error InsufficientAllowance();

	/// @dev Permit2 allowance extension attempt with a new amount that's less than the current allowance (must top up, not reduce).
	error AllowanceTooLow();

	/// @dev Charge would push `currentCycleUsed` past `maxAmountPerCycle`.
	error MaxAmountPerCycleExceeded();

	/// @dev Caller's `from` field doesn't match the subscription's signer.
	error InvalidSigner();

	/// @dev Replay protection: provided nonce doesn't match the current expected nonce.
	error InvalidNonce();

	/// @dev User-signed signature expired based on its `deadline` field.
	error Expired();

	/// @dev Cancelling a sub whose next payment is overdue is rejected; either pay
	///      the period or call `forceCancelSubscription`.
	error CannotCancelOverdue();

	/// @dev Two of (platform owner, organization, referrer) share the same address —
	///      prevents the operator from disguising a higher composite fee as separate fees
	///      routed to the same wallet.
	error DuplicateFeeRecipient();

	/// @dev Referrer fee BPS exceeds `MAX_FEE_REFERRER_BPS`.
	error ReferrerFeePercentageTooHigh();

	/// @dev Organization fee BPS exceeds `MAX_FEE_ORGANIZATION_BPS`.
	error OrganizationFeePercentageTooHigh();

	/// @dev Referrer deadline is already in the past at create time.
	error InvalidReferrerDeadline();

	/// @dev Settlement function called on a sub with a different `mode`.
	error WrongSettleMode();

	/// @dev x402 / MerchantX402: `firstNonce < nextNonce` (rewind) or `lastNonce < firstNonce` (degenerate).
	error InvalidNonceRange();

	/// @dev Receipt / report expiry has passed.
	error PayloadExpired();

	/// @dev Atomic-settle batch attestation doesn't recover to the expected authority
	///      (subscriber for X402, merchant for MerchantX402).
	error UserAttestationInvalid();

	/// @dev Caller-asserted total doesn't match the receipt-set.
	error AmountMismatch();

	/// @dev Gas refund params are invalid (`tokenPriceInWei == 0`, or `gasUsed == 0`).
	error InvalidGasRefundParams();

	/// @dev `gasUsed * tx.gasprice > MAX_GAS_REFUND_WEI` — the immutable hard ceiling fired.
	error GasRefundExceedsCap();

	/// @dev x402: the operator-supplied `gasAmount` exceeds the actual gas cost × the safety
	///      factor — guard against inflating the gas slice to swallow the merchant's payout.
	error GasClaimExceedsActual();

	/// @dev `updateMaxAmountPerCycle`: increase exceeds `currentMax * MAX_INCREASE_FACTOR_BPS / 10000`.
	error MaxIncreaseExceeded();

	/// @dev `updateMaxAmountPerCycle`: decrease below `currentCycleUsed` would break this tx's refund.
	error MaxBelowCurrentCycle();

	/// @dev `updateMaxAmountPerCycle`: no-op (new value equals current).
	error NoChange();

	/// @dev Caller-supplied proxy doesn't match the CREATE2 prediction for the supplied uuid.
	error InvalidProxy();

	/// @dev Gas refund in tokens exceeds `type(uint160).max` (Permit2 allowance cap).
	error Overflow();

	//////////////////// Fee management \\\\\\\\\\\\\\\\\\\\

	struct Fee {
		uint16 platformFeeBps;
		OrganizationFee organizationFee;
		ReferrerFee referrerFee;
	}

	/// @dev Organization fee — paid to a fixed organization address per settle.
	struct OrganizationFee {
		address payable organization;
		uint16 feeBps;
	}

	/// @dev Referrer fee. Referrer earns a cut of the PLATFORM fee (not the
	///      transaction amount): `referrerCut = platformFee * feeBps / 10000`.
	///      The `deadline` gates payout for subscriptions; ignored for one-time payments.
	struct ReferrerFee {
		address payable referrer;
		uint16 feeBps;
		uint256 deadline;
	}

	/// @notice Calculate the three fee components (platform, organization, referrer).
	function calculateFee(
		uint256 amount,
		Fee calldata fees
	) external view returns (Amounts memory amounts);

	//////////////////// Common types \\\\\\\\\\\\\\\\\\\\

	/// @dev Compact ECDSA signature. Used for both user-signed digests and
	///      EIP-1271 contract signature verification entry points (the contract
	///      packs (v, r, s) → bytes when calling SignatureChecker).
	struct Signature {
		uint8 v;
		bytes32 r;
		bytes32 s;
	}

	/// @dev Common settlement-data tuple: identifies the payment / settle attempt.
	struct Data {
		bytes16 uuid;
		address from;
		address payable to;
		address tokenAddress;
		uint256 amount;
	}

	/// @dev Permit2 PermitSingle + the user's signature (against Permit2's EIP-712 domain).
	///      Used to grant a per-sub proxy authority to pull tokens via Permit2.transferFrom.
	struct Permit2Data {
		IPermit2.PermitSingle permit;
		bytes signature;
	}

	/// @dev Permit2 SignatureTransfer (one-shot) PermitTransferFrom + the user's witness-bound
	///      signature. Used by `processTokenPayment`: the witness commits the merchant, amount,
	///      fee split, gas slice and uuid into the user's signature, so the operator cannot vary
	///      them post-signature.
	struct Permit2WitnessData {
		IPermit2.PermitTransferFrom permit;
		bytes signature;
	}

	/// @dev EIP-3009 `TransferWithAuthorization` parameters for the x402 "exact" scheme.
	///      The payer signs a STANDARD EIP-3009 authorization (any x402 client can produce it,
	///      no QBitFlow SDK) transferring `value` to the QBitFlow contract; `value` and the
	///      destination are bound by the token's own signature check. Replay is enforced by the
	///      token's per-payer `nonce` authorization-state map.
	struct Eip3009Auth {
		uint256 validAfter;
		uint256 validBefore;
		bytes32 nonce;        // random 32-byte payment id (the x402 payment nonce)
		bytes signature;      // EIP-3009 TransferWithAuthorization signature
	}

	struct Amounts {
		uint256 platformFeeAmount;
		uint256 orgFeeAmount;
		uint256 referralFeeAmount;
		uint256 merchantAmount;
	}

	//////////////////// One-time payment \\\\\\\\\\\\\\\\\\\\

	/// @dev Emitted when a one-time payment is processed (native or token).
	event PaymentProcessed(
		bytes16 uuid,
		address indexed from,
		address indexed to,
		address indexed mint,        // ERC20 address; address(0) for native
		Amounts amounts
	);

	/// @notice Process a one-time native ETH payment.
	function processPayment(
		address payable merchant,
		bytes16 uuid,
		Fee calldata fees,
		uint256 deadline,
		Signature calldata ownerSignature
	) external payable;

	/// @notice Process a one-time ERC20 payment via Permit2 SignatureTransfer + witness (trustless).
	/// @dev The user signs ONE Permit2 message whose witness binds the merchant (`data.to`), the
	///      exact `data.amount` (= service + `gasAmount`), the fee split, the gas slice and the uuid,
	///      so a compromised operator cannot redirect/re-fee/resize the payment. Gas is folded into
	///      the signed amount; the contract carves out `gasAmount` and splits the remainder. The SDK
	///      MUST build the witness with the contract's `TOKEN_PAYMENT_WITNESS` type string.
	function processTokenPayment(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		Permit2WitnessData calldata permitData,
		uint256 tokenPriceInWei
	) external;

	/// @dev Emitted when an x402 one-shot payment settles. `gasAmount` is the operator's gas
	///      slice (carved out of `data.amount` before the fee split). `requestHash` is the
	///      operator-supplied x402 HTTP-request commitment (events-only, for off-chain
	///      X-PAYMENT correlation; not user-signed under the standard EIP-3009 scheme).
	event X402PaymentProcessed(
		bytes16 uuid,
		address indexed from,
		address indexed to,
		address indexed mint,
		Amounts amounts,
		uint256 gasAmount,
		bytes32 requestHash
	);

	/// @notice Process a one-shot x402 payment (exact-amount, EIP-3009 scheme). The payer signs
	///         a STANDARD EIP-3009 `TransferWithAuthorization` (USDC/EURC; any x402 client, no
	///         QBitFlow SDK) sending `data.amount` to THIS contract. The backend quotes
	///         `data.amount = serviceAmount + gasAmount`; the contract carves out `gasAmount`
	///         (paid to the operator), splits the remainder (`splitBase = amount - gasAmount`)
	///         into platform/org/referrer fees + merchant payout, and reverts if `gasAmount`
	///         exceeds the actual gas cost × a safety factor (anti-inflation guard).
	/// @dev Replay is enforced by the token's EIP-3009 nonce map. `transferWithAuthorization`
	///      is submittable by anyone; if the auth is front-run straight to the token, this call
	///      reverts (nonce used) and the stranded funds are recoverable via `rescueX402`.
	function processX402PaymentExact(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		Eip3009Auth calldata auth,
		bytes32 requestHash,
		uint256 tokenPriceInWei
	) external;

	/// @notice Owner-only recovery for an x402 payment whose EIP-3009 authorization was
	///         submitted directly to the token (front-run), landing `data.amount` in this
	///         contract without running the split. Distributes funds the contract already
	///         holds, using the same split math as `processX402PaymentExact` (no token pull).
	function rescueX402(
		Data calldata data,
		Fee calldata fees,
		uint256 gasAmount,
		bytes32 requestHash
	) external;

	//////////////////// Subscription \\\\\\\\\\\\\\\\\\\\

	/// @dev v2 minimal subscription state. Fields signed into the user's digest
	///      (frequency, tokenAddress, sessionSigner, fees, mode) are NOT stored on
	///      this struct — they're rebuilt and digest-verified on every call.
	struct Subscription {
		address signer;
		bool active;
		bool stopped;
		SettleMode mode;
		uint64 nextNonce;
		uint256 nextPaymentDue;
		uint256 maxAmountPerCycle;
		uint256 currentCycleUsed;

		bytes32 digest;
	}

	/// @dev Off-chain x402 receipt leaf. Hashed as `keccak256(abi.encode(Receipt))`.
	struct Receipt {
		bytes16 uuid;
		uint64 nonce;
		uint64 expiry;
		uint256 amount;
		bytes32 requestHash;
		address sessionSigner;
	}

	/// @dev Args for the optional atomic-settle inside the rotation functions.
	///      Only used when `doAtomicSettle == true`; ignored otherwise.
	struct RotateSettleArgs {
		uint256 amount;
		uint64 firstNonce;
		uint64 lastNonce;
		bytes32 merkleRoot;
		bytes attestation;           // REQUIRED in this branch (period guard bypass); signed by
		                             // the subscriber for X402, the merchant for MerchantX402
	}

	/// @dev Unified sub-creation input. Same struct for all three SettleModes.
	///      Fields signed in the user digest: `data.to`, `data.tokenAddress`,
	///      `frequency`, `data.uuid`, `organizationFee.organization`,
	///      `referrerFee.referrer`, `referrerFee.feeBps`, `referrerFee.deadline`,
	///      `sessionSigner`, `mode`, `maxAmountPerCycle`.
	struct SubTerms {
		Data data;                          // uuid, from, to, tokenAddress, initial amount
		uint256 maxAmountPerCycle;
		uint32 frequency;
		SettleMode mode;
		address sessionSigner;              // 0x0 for Regular; required for X402 / MerchantX402
		                                    // (the merchant's signing key for MerchantX402)
		Permit2Data permit2Data;            // grants the per-sub proxy a Permit2 allowance
		Fee fees;
		Signature userSig;                  // QBitFlow EIP-712 sig over the rest
	}

	/// @dev Emitted when a per-sub proxy is deployed via CREATE2 on first sub creation
	///      (or first one-time-payment with that uuid). Useful for off-chain indexers.
	event ProxyDeployed(
		bytes16 indexed uuid,
		address proxy
	);

	/// @dev Emitted when a subscription is created. Canonical schema — parity with
	///      Solana's `SubscriptionCreated`.
	event SubscriptionCreated(
		bytes16 uuid,
		address indexed subscriber,
		address indexed merchant,
		address indexed mint,
		uint256 nextPaymentDue,
		uint256 initialAllowance,
		uint32 frequency,
		address organization,
		address referral,
		uint16 referralFeeBps,
		uint256 referralDeadline,
		SettleMode mode,
		address sessionSigner
	);

	/// @dev Emitted when a Regular-mode subscription payment is processed.
	event SubscriptionPaymentProcessed(
		bytes16 uuid,
		address indexed subscriber,
		address indexed mint,
		uint256 nextPaymentDue,
		Amounts amounts,
		uint256 remainingAllowance
	);

	/// @dev Emitted when an x402 batch is settled. The merkle root is the
	///      receipt-set commitment (events-only; no on-chain root storage).
	event X402BatchSettled(
		bytes16 indexed uuid,
		address indexed subscriber,
		address indexed mint,
		bytes32 merkleRoot,
		uint64 firstNonce,
		uint64 lastNonce,
		uint256 nextPaymentDue,
		Amounts amounts,
		uint256 remainingAllowance
	);

	/// @dev Emitted when a MerchantX402 batch is settled. Same shape as X402BatchSettled;
	///      distinct event so off-chain indexers can tell merchant-attested settlements apart.
	///      The merkle root commits to the merchant-signed usage-report set.
	event MerchantX402BatchSettled(
		bytes16 indexed uuid,
		address indexed subscriber,
		address indexed mint,
		bytes32 merkleRoot,
		uint64 firstNonce,
		uint64 lastNonce,
		uint256 nextPaymentDue,
		Amounts amounts,
		uint256 remainingAllowance
	);

	/// @dev Emitted when the session signer is rotated (subscriber-authorized for X402,
	///      merchant-authorized for MerchantX402).
	event SessionSignerRotated(
		bytes16 indexed uuid,
		address oldSessionSigner,
		address newSessionSigner,
		bool settledInSameTx
	);

	/// @dev Emitted on user-initiated cancel (Regular + PAYG).
	event SubscriptionCancelled(bytes16 uuid);

	/// @dev Emitted on owner-forced cancel (distinct so off-chain monitoring can detect).
	event SubscriptionForceCancelled(bytes16 uuid);

	/// @dev Emitted when a PAYG sub is marked stopped (final-billing pending at next settle).
	event SubscriptionStopped(bytes16 uuid);

	/// @dev Emitted when `maxAmountPerCycle` is updated (increase or decrease).
	event MaxAmountPerCycleUpdated(bytes16 uuid, uint256 newMaxAmountPerCycle);

	/// @dev Emitted when the per-sub proxy's Permit2 allowance is extended.
	event AllowanceExtended(bytes16 indexed uuid, uint160 newAmount, uint48 newExpiration);

	/// @notice Create a new subscription. Unified entry for Regular / X402 / MerchantX402.
	function createSubscription(SubTerms calldata terms, uint256 tokenPriceInWei) external;

	/// @notice Execute a Regular-mode subscription payment.
	function executeSubscription(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		uint256 tokenPriceInWei
	) external;

	/// @notice Settle an x402 batch via merkle-root commitment.
	function settleX402Batch(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		uint256 tokenPriceInWei
	) external;

	/// @notice Settle a MerchantX402 batch via merkle-root commitment over merchant-signed
	///         usage reports. Same shape as settleX402Batch; the sub must be MerchantX402 mode.
	function settleMerchantX402Batch(
		Data calldata data,
		uint32 frequency,
		Fee calldata fees,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		uint256 tokenPriceInWei
	) external;

	/// @notice Rotate the session signer (X402 mode — subscriber-authorized). Optionally
	///         settles a final batch under the OLD signer in the same tx. The atomic settle
	///         bypasses the period guard but does NOT roll the period (no nextPaymentDue
	///         advance, cumulative cap), so it cannot mint extra per-cycle headroom.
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
	) external;

	/// @notice Rotate the merchant's signing key (MerchantX402 mode — merchant-authorized).
	///         Same shape and atomic-settle semantics as rotateSessionSigner, but the rotation
	///         and the atomic-settle attestation are signed by the merchant (`data.to`).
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
	) external;

	/// @notice User-signed cancel (Regular mode).
	function cancelSubscription(bytes16 uuid, Signature calldata signature) external;

	/// @notice User-signed cancel (X402 / MerchantX402 — marks stopped, final-bill at next settle).
	function cancelPayAsYouGoSubscription(bytes16 uuid, Signature calldata signature) external;

	/// @notice Owner-forced cancel without user signature (disputes / chargebacks).
	function forceCancelSubscription(bytes16 uuid) external;

	/// @notice Update the per-cycle cap. Allows increase up to 3× current (phishing guard)
	///         and decrease floored at `currentCycleUsed` (so this tx's gas refund doesn't blow the cap).
	/// @dev The cap is bound by the create-time digest (v2 fix). On update, the contract
	///      MUST recompute the digest with the new cap and rewrite `subscription.digest`.
	///      Caller passes the structural fields (frequency, fees, sessionSigner) so the
	///      contract can verify-then-rewrite the digest atomically. The structural fields
	///      themselves are validated against the OLD digest before the cap change applies.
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
	) external;

	/// @notice Extend the per-sub proxy's Permit2 allowance. The new amount fully
	///         REPLACES the current Permit2 allowance for `(user, token, proxy)` —
	///         user signs the new total in the Permit2 PermitSingle (wallet shows the
	///         per-sub amount; per-sub isolation preserved).
	/// @dev No QBitFlow-domain user sig needed — the Permit2 sig itself authorizes,
	///      and Permit2's nonce bitmap protects against replay.
	function extendAllowance(
		bytes16 uuid,
		Permit2Data calldata permit2Data,
		uint256 tokenPriceInWei
	) external;

	/// @notice View: full subscription state. Session signer is NOT included — track
	///         it via event log (Created + Rotated).
	function getSubscription(bytes16 uuid) external view returns (Subscription memory);

	/// @notice View: next valid nonce for x402 batches / merchant reports.
	function getNextNonce(bytes16 uuid) external view returns (uint64);

	/// @notice View: compute the per-sub proxy address for `uuid`. Useful for
	function getProxyAddress(bytes16 uuid) external view returns (address);

	//////////////////// Admin \\\\\\\\\\\\\\\\\\\\

	/// @dev Emitted on owner / cosigner rotation.
	event OwnerUpdated(address newOwner);
	event CosignerUpdated(address newCosigner);

	/// @notice Rotate the owner. Requires the current cosigner's signature.
	function updateOwner(address newOwner, uint256 nonce, Signature calldata cosignerSig) external;

	/// @notice Rotate the cosigner. Requires the current cosigner's signature.
	function updateCosigner(address newCosigner, uint256 nonce, Signature calldata cosignerSig) external;

	/// @notice View: current nonce for a signer (used in updateMaxAmount, updateOwner,
	///         updateCosigner, rotateSessionSigner).
	function nonceOf(address signer) external view returns (uint256);

	//////////////////// Gas Refund \\\\\\\\\\\\\\\\\\\\

	/// @dev Emitted when a gas refund is successfully processed.
	event GasRefundProcessed(bytes16 uuid, uint256 amount);

	//////////////////// Identity views \\\\\\\\\\\\\\\\\\\\

	function ownerAddress() external view returns (address);
	function cosignerAddress() external view returns (address);
}
