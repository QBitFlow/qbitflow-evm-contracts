// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.28;

import "./IQBitFlowPaymentSystem.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @dev Only standard ERC-20 tokens are supported. Fee-on-transfer / rebasing tokens
///      are NOT supported and may break fee accounting — onboarding is gated off-chain by the operator.
/// @dev The operator (`owner`) supplies `gasPrice` and `tokenPriceInWei` for gas refunds.
///      Users bound the maximum total spend by signing a finite `permitParams.allowance`
///      (one-time) or `maxAmount` (subscriptions). Sign only after reviewing the
///      worst-case total = principal + max gas-refund headroom.

import "./proxy/QBitFlowProxyFactory.sol";



/**
 * @title QBitFlowPaymentSystem
 * @dev Implementation of a non-custodial payment and subscription system on Ethereum
 * @notice This contract handles one-time payments and recurring subscriptions with a processing fee
 * @author QBitFlow Team
 */
contract QBitFlowPaymentSystem is IQBitFlowPaymentSystem, ReentrancyGuard, EIP712 {

	// Constants
	uint16 private constant FEE_DENOMINATOR = 10000;
	uint32 private constant MIN_FREQUENCY = 1 hours; // Minimum frequency for subscriptions (1 hour), cap drain rate
	uint16 private constant MIN_FEE_FOR_CONTRACT_BPS = 50; // 0.50% minimum fee for contract
	uint16 public constant MAX_FEE_PLATFORM_BPS = 1500; // 15% maximum fee (for the contract fee alone, without organization fee)
	uint16 public constant MAX_FEE_ORGANIZATION_BPS = 5000; // 50% maximum fee for the organization fee
	uint16 public constant MAX_FEE_REFERRER_BPS = 5000; // Referrer can take at most 50% of the platform fee

	// Hard ceiling on the wei cost the operator can claim as gas reimbursement. Trust-minimizing:
	// no owner knob. Sized to never bind during honest
	// operation (~0.005-0.02 ETH per heavy tx on L1; mirror of Solana's 0.1 SOL ceiling).
	uint256 public constant MAX_GAS_REFUND_WEI = 0.1 ether;

	// Per-function `overhead` literals fed into the `gasRefund` modifier — tuned via the
	// `gasRefund.spec.js` ratio benchmark to keep refund/actual within [0.98, 1.15]. Bumping
	// these requires re-running the benchmark.
	// Two overheads because rotateSessionSigner has two distinct gas envelopes:
	//   - plain (no atomic settle): refundGas is the first factory-touch in the tx, so its
	//     SLOADs hit cold slots (~60k more than warm). Needs the larger overhead.
	//   - atomic settle: _settleMem already warmed the factory slots, so the modifier's
	//     refundGas pays warm-SLOAD prices. Needs the smaller overhead.
	uint32 private constant ROTATE_PLAIN_OVERHEAD = 72_000;
	uint32 private constant ROTATE_ATOMIC_OVERHEAD = 8_000;

	// Per-call cap on how much updateMaxAmount can raise the cap relative to the current payment
	// amount. 30000 / 10000 = 3x. Mirrors Solana's MAX_INCREASE_FACTOR_BPS — phishing protection
	// that makes "trick the user into approving an absurd max" require multiple txs.
	uint16 public constant MAX_INCREASE_FACTOR_BPS = 30_000;

	address private owner;
	address private cosigner;

    // Type hashes

    // createSubscription: signed by the subscriber. Binds referrer + sessionSigner + mode so the
    // operator cannot tamper with any of these post-signature.
    bytes32 private constant CREATE_SUBSCRIPTION_TYPEHASH = keccak256(
        "createSubscription(address merchant,address tokenAddress,uint32 frequency,bytes16 uuid,address organization,address referrer,uint16 referrerBps,uint256 referrerDeadline,address sessionSigner,uint8 mode)"
    );

	// cancelSubscription: signed by the subscriber. Replay-safe via subscription.active state.
	bytes32 private constant CANCEL_SUBSCRIPTION_TYPEHASH = keccak256(
		"cancelSubscription(bytes16 uuid)"
	);

	// updateMaxAmount: signed by the subscriber. Replay-safe via per-signer nonce.
	bytes32 private constant UPDATE_MAX_AMOUNT_TYPEHASH = keccak256(
		"updateMaxAmount(bytes16 uuid,uint256 newMaxAmount,uint256 nonce)"
	);

	// updateOwner: signed by the cosigner. Replay-safe via cosigner nonce.
	bytes32 private constant UPDATE_OWNER = keccak256(
		"updateOwner(address newOwner,uint256 nonce)"
	);

	// updateCosigner: signed by the current cosigner. Replay-safe via cosigner nonce.
	bytes32 private constant UPDATE_COSIGNER = keccak256(
		"updateCosigner(address newCosigner,uint256 nonce)"
	);

	// x402 BatchAttestation: optional user co-sign of the (firstNonce,lastNonce,total,root) tuple.
	// Unique per batch by construction, so no extra nonce is needed.
	bytes32 private constant BATCH_ATTESTATION_TYPEHASH = keccak256(
		"BatchAttestation(bytes16 uuid,uint64 firstNonce,uint64 lastNonce,uint256 totalAmount,bytes32 receiptsMerkleRoot)"
	);

	// UsageReport: merchant-signed payload settling a single MerchantReport-mode billing.
	// Nonce-protected (the report's own `nonce` field, sequenced against subscription.nextNonce).
	bytes32 private constant USAGE_REPORT_TYPEHASH = keccak256(
		"UsageReport(bytes16 uuid,uint64 nonce,uint64 expiry,uint256 amount,bytes32 dataHash)"
	);

	// rotateSessionSigner: signed by the subscriber. Replay-safe via per-signer nonce. Binds the
	// new signer + optional atomic-settle batch summary (when used) into the digest the user signs.
	bytes32 private constant ROTATE_SESSION_SIGNER_TYPEHASH = keccak256(
		"rotateSessionSigner(bytes16 uuid,address newSessionSigner,uint256 nonce)"
	);


	// State variables
	mapping(bytes16 => Subscription) private subscriptions; // Mapping of subscription UUIDs to Subscription structs

	// Per-signer nonce for replay protection on signed admin operations
	// (updateMaxAmount, updateOwner, updateCosigner, rotateSessionSigner).
	mapping(address => uint256) private nonces;

	// Merkle roots / batch storage were removed: parity with Solana, which emits the root in
	// events only. Off-chain reconstruction via X402BatchSettled logs.

	QBitFlowProxyFactory private immutable factory; // The factory contract that creates proxy instances, handling payment streams

	// Inherits from Ownable and EIP712
	// Ownable constructor sets the deployer as the initial owner
	// EIP712 constructor sets the domain separator for EIP-712 signatures
	constructor(address _cosigner) EIP712("QBitFlow", "1") {
		// Create the proxy factory instance
		// Proxies are used to manage payment streams and allowances for subscriptions
		// When creating a permit, the tuple (owner, spender, tokenAddress) must be unique, so we need proxies to allow multiple subscriptions with the same token for a user
		// The factory will create proxies as needed, and reuse existing ones if they are not already used for a (owner, spender, tokenAddress) tuple
		factory = new QBitFlowProxyFactory(address(this));
		owner = msg.sender;
		cosigner = _cosigner;
	}

	function ownerAddress() external view returns (address) {
		return owner;
	}

	function cosignerAddress() external view returns (address) {
		return cosigner;
	}

	/**
	 * @dev Returns the current nonce for a signer. Off-chain signers must read this
	 *      and include it in their next signed admin payload (updateMaxAmount,
	 *      updateOwner, updateCosigner) to be accepted.
	 */
	function nonceOf(address signer) external view returns (uint256) {
		return nonces[signer];
	}

	/**
	 * @dev Updates the owner of the contract
	 * @param newOwner The address of the new owner
	 * @param nonce The cosigner's current nonce (replay protection)
	 * @param cosignerSignature The signature from the cosigner
	 */
	function updateOwner(address newOwner, uint256 nonce, Signature calldata cosignerSignature) external onlyOwner {
		if (newOwner == address(0) || newOwner == owner || newOwner == cosigner) revert InvalidAddress();

		_consumeNonce(cosigner, nonce);

		// Validate the signature from the cosigner
		if (!validateSignature(
				abi.encode(
					UPDATE_OWNER,
					newOwner,
					nonce
				),
				cosigner,
				cosignerSignature
			)) revert InvalidSignature();

		owner = newOwner;
	}

	/**
	 * @dev Updates the cosigner of the contract. Mirror of updateOwner — requires the
	 *      current owner to call AND a valid signature from the current cosigner over
	 *      the new cosigner address. This means a compromise of either key alone is
	 *      not sufficient to rotate the cosigner.
	 * @param newCosigner The address of the new cosigner
	 * @param nonce The current cosigner's nonce (replay protection)
	 * @param cosignerSignature The signature from the current cosigner authorizing the rotation
	 */
	function updateCosigner(address newCosigner, uint256 nonce, Signature calldata cosignerSignature) external onlyOwner {
		if (newCosigner == address(0) || newCosigner == owner || newCosigner == cosigner) revert InvalidAddress();

		_consumeNonce(cosigner, nonce);

		if (!validateSignature(
				abi.encode(
					UPDATE_COSIGNER,
					newCosigner,
					nonce
				),
				cosigner,
				cosignerSignature
			)) revert InvalidSignature();

		cosigner = newCosigner;
	}

	function _consumeNonce(address signer, uint256 expected) internal {
		if (nonces[signer] != expected) revert InvalidNonce();
		unchecked { nonces[signer] = expected + 1; }
	}


	/**
	 * @dev Hard-reverting gas refund. Pulls `gasUsed * gasPrice` (converted to tokens) from the
	 *      user to the operator. Every code path that calls this MUST produce a real refund:
	 *      callers that don't want one (e.g. cancelSubscription) must not invoke gasRefund.
	 *
	 * Semantics mirror Solana's `compute_refund`:
	 *   - All three inputs (gasUsed, gasPrice, tokenPriceInWei) must be non-zero — else revert.
	 *   - `gasCostInWei > MAX_GAS_REFUND_WEI` reverts (trust-minimizing hard ceiling).
	 *   - Token conversion uses ceiling division (favor the operator by ≤1 token-unit/call).
	 *   - Subscription path enforces headroom against `subscription.maxAmount`.
	 *   - Any transfer failure reverts the whole tx — no try/catch, no GasRefundFailed event.
	 */
	function refundGas(
		uint256 gasUsed,
		uint256 gasPrice,
		uint256 tokenPriceInWei,
		bytes16 uuid,
		address signer,
		address token,
		bool forSubscription
	) internal returns (uint256) {
		if (tokenPriceInWei == 0 || gasPrice == 0 || gasUsed == 0) revert InvalidGasRefundParams();

		uint256 gasCostInWei = gasUsed * gasPrice;
		if (gasCostInWei > MAX_GAS_REFUND_WEI) revert GasRefundExceedsCap();

		// Ceiling division — parity with Solana's compute_refund.
		uint256 gasRefundInTokens = (gasCostInWei * tokenPriceInWei + 1e18 - 1) / 1e18;

		if (forSubscription) {
			Subscription storage subscription = subscriptions[uuid];
			// If the subscription was cancelled in-flow (PAYG final-billing path), the caller
			// invoked refundGas() explicitly BEFORE deletion. The modifier's later auto-refund
			// would have nothing to charge against.
			if (!subscription.active) return gasRefundInTokens;

			if (subscription.currentPaymentAmount + gasRefundInTokens > subscription.maxAmount) {
				revert MaxAmountExceeded();
			}

			factory.fetchFundsFromProxy(signer, uuid, gasRefundInTokens);
			factory.transferTo(token, owner, gasRefundInTokens);
		} else {
			SafeERC20.safeTransferFrom(IERC20(token), signer, owner, gasRefundInTokens);
		}

		emit GasRefundProcessed(uuid, gasRefundInTokens);
		return gasRefundInTokens;
	}

	// Refunds gas costs (paid by the operator) to the operator in tokens, charged to the user
	// who initiated the underlying intent. The user effectively pays gas in the token of the
	// payment so they don't need to hold native currency.
	// If the wrapped call reverts, this modifier never executes its epilogue, so the user is
	// not charged (the operator absorbs the gas of the failed tx). If `refundGas` reverts post-
	// execution, that bubbles up and the whole tx reverts — by design (every refund must produce
	// a real refund; see `refundGas` doc).
	modifier gasRefund(uint256 gasPrice, uint256 tokenPriceInWei, bytes16 uuid, address signer, address token, bool forSubscription, uint16 overhead) {
		uint256 initialGas = gasleft();
		_;
		uint256 gasUsed = initialGas - gasleft() + 23000 + overhead; // base tx cost + per-function overhead
		refundGas(gasUsed, gasPrice, tokenPriceInWei, uuid, signer, token, forSubscription);
	}

	modifier onlyOwner() {
		if (msg.sender != owner) revert InvalidSigner();
		_;
	}

	// Owner can withdraw collected funds
    function withdrawFromContract(address token, uint256 amount) external onlyOwner {
		SafeERC20.safeTransfer(IERC20(token), owner, amount);
    }



	//////////////////// Fee management \\\\\\\\\\\\\\\\\\\\

	/**
	 * @dev Calculates the platform fee, organization fee, and referrer fee for a given payment amount and fee configuration.
	 * @dev assumes _validateFeeRecipients has already been called to ensure valid and non-overlapping fee recipients.
	 */
    function calculateFee(
		uint256 amount,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee
	) public pure override returns (uint256 platformFee, uint256 orgFeeAmount, uint256 referrerFeeAmount) {
		if (amount == 0) revert ZeroAmount();

		// Validate fee percentages
		if (feeBps > MAX_FEE_PLATFORM_BPS) revert InvalidFeePercentage();
		if (organizationFee.feeBps > MAX_FEE_ORGANIZATION_BPS) revert OrganizationFeePercentageTooHigh();
		if (referrerFee.feeBps > MAX_FEE_REFERRER_BPS) revert ReferrerFeePercentageTooHigh();

		if (feeBps < MIN_FEE_FOR_CONTRACT_BPS) {
			feeBps = MIN_FEE_FOR_CONTRACT_BPS; // Enforce minimum platform fee percentage
		}

		// Gross platform fee — before referrer cut
		uint256 grossPlatformFee = (amount * feeBps) / FEE_DENOMINATOR;

		// Referrer takes a slice of the platform's gross. The merchant/org cuts are unaffected.
		if (referrerFee.deadline >= block.timestamp && referrerFee.feeBps > 0) {
			referrerFeeAmount = (grossPlatformFee * referrerFee.feeBps) / FEE_DENOMINATOR;
		}
		platformFee = grossPlatformFee - referrerFeeAmount;

		// Organization fee, calculated against the post-platform amount.
		if (organizationFee.feeBps > 0) {
			orgFeeAmount = ((amount - grossPlatformFee) * organizationFee.feeBps) / FEE_DENOMINATOR;
		}
    }

	/**
	 * @dev Validates that the three fee recipients (platform owner, organization, referrer)
	 *      are mutually distinct whenever the corresponding fee BPS is non-zero. Prevents the
	 *      operator from collapsing three fees into a single wallet to disguise a higher take.
	 *      Also enforces the referrer-BPS cap.
	 */
	function _validateFeeRecipients(address recipient, OrganizationFee calldata org, ReferrerFee calldata ref) internal view {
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


	//////////////////// One-time payment \\\\\\\\\\\\\\\\\\\\

    function processPayment(
		address payable merchant,
		uint16 feeBps,
		bytes16 uuid,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee
	)
        external
        payable
        override
        nonReentrant
		// No gas refund, gas fees paid by the sender in native currency directly
    {
        if (merchant == address(0)) revert InvalidAddress();
		if (merchant == msg.sender) revert InvalidAddress();

        _validateFeeRecipients(merchant, organizationFee, referrerFee);

		(uint256 feeAmount, uint256 orgFeeAmount, uint256 referrerFeeAmount) =
			calculateFee(msg.value, feeBps, organizationFee, referrerFee);

		uint256 remainingAmount = msg.value - feeAmount - orgFeeAmount - referrerFeeAmount;

        // Transfer net platform fee
        (bool feeSuccess, ) = owner.call{value: feeAmount}("");
        if (!feeSuccess) revert TransferFailed("Transfer fee to recipient failed");

		if (orgFeeAmount > 0) {
			(bool orgFeeSuccess, ) = organizationFee.organization.call{value: orgFeeAmount}("");
			if (!orgFeeSuccess) revert TransferFailed("Transfer organization fee failed");
		}

		if (referrerFeeAmount > 0) {
			(bool refSuccess, ) = payable(referrerFee.referrer).call{value: referrerFeeAmount}("");
			if (!refSuccess) revert TransferFailed("Transfer referrer fee failed");
		}

        (bool merchantSuccess, ) = merchant.call{value: remainingAmount}("");
        if (!merchantSuccess) revert TransferFailed("Transfer to merchant failed");

        emit PaymentProcessed(
			uuid,
			msg.sender,
			merchant,
			address(0),                // ETH path — no token contract
			remainingAmount,
			feeAmount,
			orgFeeAmount,
			referrerFeeAmount
        );
    }

    function processTokenPayment(
		Data calldata data,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		PermitParams calldata permitParams,
		bool permitSupported,
		GasRefund calldata gasRefundData
    ) external
        override
        nonReentrant
		onlyOwner
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, false, 0)
    {
        if (data.to == address(0) || data.tokenAddress == address(0)) revert InvalidAddress();
		if (data.to == data.from) revert InvalidAddress();

		_validateFeeRecipients(data.to, organizationFee, referrerFee);

		(uint256 feeAmount, uint256 organizationFeeAmount, uint256 referrerFeeAmount) =
			calculateFee(data.amount, feeBps, organizationFee, referrerFee);

		// Use the permit to set allowance
		if (permitSupported) {
			// Spender must be this contract for a processTokenPayment call (one-time payment)
			if (permitParams.spender != address(this)) revert InvalidAddress();

			// Ensure the allowance cover the amount
			if (permitParams.allowance <= data.amount) {
				revert InsufficientAllowance();
			}

			// No need to validate the signature, the permit function will do it and revert if invalid
			try IERC20Permit(data.tokenAddress).permit(
				data.from,
				address(this),
				permitParams.allowance,
				permitParams.deadline,
				permitParams.signature.v,
				permitParams.signature.r,
				permitParams.signature.s
			) {
				// Permit was successful
			} catch {
				revert InvalidSignature();
			}
		} else {
			// If permit is supported, the validation of the signature is done in the permit function
			// If not, the user must have approved this contract to spend the tokens
			// This function cannot be called by the backend to use an allowance created for a subscription as the spender for a one-time payment is always this contract, so no need to validate the signature here
			uint256 allowance = IERC20(data.tokenAddress).allowance(data.from, address(this));
			if (allowance <= data.amount) {
				revert InsufficientAllowance();
			}
		}

        IERC20 token = IERC20(data.tokenAddress);

		uint256 remainingAmount = data.amount - feeAmount - organizationFeeAmount - referrerFeeAmount;

        // Pull principal from sender
		SafeERC20.safeTransferFrom(token, data.from, address(this), data.amount);

        // Net platform fee
		SafeERC20.safeTransfer(token, owner, feeAmount);

		if (organizationFeeAmount > 0) {
			SafeERC20.safeTransfer(token, organizationFee.organization, organizationFeeAmount);
		}

		if (referrerFeeAmount > 0) {
			SafeERC20.safeTransfer(token, referrerFee.referrer, referrerFeeAmount);
		}

		SafeERC20.safeTransfer(token, data.to, remainingAmount);

		// Unified PaymentProcessed event (token + ETH paths share the schema; `mint` carries
		// the token address or zero for ETH). The token payment is gas-refunded via the
		// `gasRefund` modifier, but `refundAmount` is computed inside the modifier and not
		// readily accessible here — leave as 0; clients can correlate with GasRefundProcessed.
        emit PaymentProcessed(
			data.uuid,
			data.from,
			data.to,
			data.tokenAddress,
			remainingAmount,
			feeAmount,
			organizationFeeAmount,
			referrerFeeAmount
        );
    }


	
	//////////////////// Subscription \\\\\\\\\\\\\\\\\\\\

	function _createSubscription(
		Data calldata data,
		uint256 maxAmount,
		uint32 frequency,
		PermitParams calldata permitParams,
		Signature calldata signature,
		bool permitSupported,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		SettleMode mode
	) internal returns (uint256) {
		if (frequency < MIN_FREQUENCY) revert InvalidFrequency();
		if (data.to == address(0) || data.tokenAddress == address(0)) revert InvalidAddress();
		if (data.to == data.from) revert InvalidAddress();
		
		if (data.amount == 0) revert ZeroAmount(); // No charge on creation, but initiates the amount for the subscription (and next payments)
		if (maxAmount <= data.amount) revert MaxAmountExceeded();

		_validateFeeRecipients(data.to, organizationFee, referrerFee);

		if (referrerFee.feeBps > 0 && referrerFee.deadline <= block.timestamp) {
			revert InvalidReferrerDeadline();
		}

		// EIP-712 digest binds: payment-routing params, referrer arrangement, AND
		// the chosen sessionSigner + settlement mode. Stored at create; re-derived and
		// compared (no ECDSA recovery) on every settlement call.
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
			uint8(mode)
		)));

		address recovered = ECDSA.recover(digest, signature.v, signature.r, signature.s);
		if (recovered == address(0) || recovered != data.from) revert InvalidSignature();

		if (subscriptions[data.uuid].active) revert SubscriptionAlreadyExists();

		if (permitParams.allowance <= data.amount) {
			revert InsufficientAllowance();
		}

		factory.createPaymentStream(data.uuid, data.from, data.tokenAddress, permitParams.spender, QBitFlowProxyFactory.PermitParams({
			allowance: permitParams.allowance,
			deadline: permitParams.deadline,
			v: permitParams.signature.v,
			r: permitParams.signature.r,
			s: permitParams.signature.s
		}), permitSupported);

		// Regular subs: first bill is due immediately. Batched subs (X402 / MerchantReport):
		// first settlement opens after `frequency`, matching the "bill at end of period" intuition.
		uint256 nextPaymentDue = mode == SettleMode.Regular
			? block.timestamp
			: block.timestamp + frequency;

		Subscription storage s = subscriptions[data.uuid];
		s.signer = data.from;
		s.active = true;
		s.stopped = false;
		s.mode = mode;
		s.nextNonce = 0;
		s.nextPaymentDue = nextPaymentDue;
		s.digest = digest;
		s.maxAmount = maxAmount;
		s.currentPaymentAmount = data.amount;
		// sessionSigner is NOT stored — the digest is the single source of truth.

		return nextPaymentDue;
	}

	/// @dev Recomputes the subscription's create-time digest from caller-supplied params
	///      (sessionSigner included) and reverts if it doesn't match the stored digest.
	///      sessionSigner is no longer stored on the Subscription struct — the digest is
	///      the single source of truth, so the caller (relayer) must supply the current
	///      session signer with every settle. Rotation rewrites `subscription.digest`,
	///      flipping which signer is accepted from then on.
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
			uint8(subscription.mode)
		)));
		if (digest != subscription.digest) revert InvalidSignature();
	}

	/// @dev Shared settlement core. Verifies cap + allowance, pulls funds from the proxy,
	///      distributes platform / org / referrer / merchant payouts. Updates currentPaymentAmount.
	///      Period advancement and nonce bookkeeping happen in the caller (mode-specific).
	function _settle(
		Subscription storage subscription,
		Data calldata data,
		uint256 amount,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee
	) internal returns (uint256 feeAmount, uint256 organizationFeeAmount, uint256 referrerFeeAmount, uint256 remainingAllowance) {
		if (amount == 0) revert ZeroAmount();
		if (amount >= subscription.maxAmount) revert MaxAmountExceeded();

		remainingAllowance = factory.getRemainingReservation(subscription.signer, data.uuid);
		if (remainingAllowance <= amount) revert InsufficientAllowance();

		remainingAllowance = remainingAllowance - amount;

		(feeAmount, organizationFeeAmount, referrerFeeAmount) =
			calculateFee(amount, feeBps, organizationFee, referrerFee);

		uint256 remainingAmount = amount - feeAmount - organizationFeeAmount - referrerFeeAmount;

		factory.fetchFundsFromProxy(subscription.signer, data.uuid, amount);
		factory.transferTo(data.tokenAddress, owner, feeAmount);

		if (organizationFeeAmount > 0) {
			factory.transferTo(data.tokenAddress, organizationFee.organization, organizationFeeAmount);
		}

		if (referrerFeeAmount > 0) {
			factory.transferTo(data.tokenAddress, referrerFee.referrer, referrerFeeAmount);
		}

		factory.transferTo(data.tokenAddress, data.to, remainingAmount);

		subscription.currentPaymentAmount = amount;
	}


    function createSubscription(
        Data calldata data,
		uint256 maxAmount,
        uint32 frequency,
		PermitParams calldata permitParams,
		bool permitSupported,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		SettleMode mode,
		Signature calldata signature,
		GasRefund calldata gasRefundData
    )
        external
        override
		onlyOwner
		nonReentrant
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, 61000)
    {
		// Regular subs are operator-direct: sessionSigner is irrelevant and must be zero for hygiene.
		if (mode != SettleMode.Regular) revert WrongSettleMode();
		if (sessionSigner != address(0)) revert InvalidAddress();

		uint256 nextPaymentDue = _createSubscription(
			data, maxAmount, frequency, permitParams, signature, permitSupported,
			organizationFee, referrerFee, sessionSigner, mode
		);

        emit SubscriptionCreated(
			data.uuid,
			data.from,
			data.to,
			data.tokenAddress,
			nextPaymentDue,
			permitParams.allowance,
			frequency,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			mode,
			sessionSigner
        );
    }

    function executeSubscription(
        Data calldata data,
		uint32 frequency,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		GasRefund calldata gasRefundData
    )
		external
        override
        nonReentrant
		onlyOwner
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, 6000)
    {
		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.Regular) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert PaymentNotDueYet();

		// Regular subs always commit `sessionSigner = address(0)` at creation (hygiene check in
		// `createSubscription`); pass that here so the digest recompute matches.
		_verifySubscriptionDigest(subscription, data, frequency, organizationFee, referrerFee, address(0));

		(uint256 feeAmount, uint256 organizationFeeAmount, uint256 referrerFeeAmount, uint256 remainingAllowance) = _settle(subscription, data, data.amount, feeBps, organizationFee, referrerFee);

		// Regular subs anchor on the previous due date — back-bills missed periods one at a time.
		unchecked {
			subscription.nextPaymentDue = subscription.nextPaymentDue + frequency;
		}

		emit SubscriptionPaymentProcessed(
			data.uuid,
			subscription.signer,
			data.tokenAddress,
			subscription.nextPaymentDue,
			remainingAllowance, // remainingAllowance will be updated by the gasRefund modifier, but emit it here as well for easier off-chain tracking of the allowance evolution across the payment and refund
			data.amount,
			feeAmount,
			organizationFeeAmount,
			referrerFeeAmount
		);
    }


	// Cancel subscription. User can cancel on chain, or via the backend with a valid signature.
	// Intentionally blocked when overdue: forces the user to either pay the pending period
	// or request a forceCancelSubscription via the operator. This prevents users from
	// dodging a due payment by signing a cancellation when overdue.
	function cancelSubscription(bytes16 uuid, Signature calldata signature) external override nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) return; // already inactive: no-op

		if (!validateSignature(
			abi.encode(
				CANCEL_SUBSCRIPTION_TYPEHASH,
				uuid
			),
			subscription.signer,
			signature
		)) revert InvalidSignature();

		if (block.timestamp >= subscription.nextPaymentDue) revert CannotCancelOverdue();

		factory.cancelStream(subscription.signer, uuid);
		delete(subscriptions[uuid]);

		emit SubscriptionCancelled(uuid);
	}

	function forceCancelSubscription(bytes16 uuid) external onlyOwner nonReentrant override {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) return;

		factory.cancelStream(subscription.signer, uuid);
		delete(subscriptions[uuid]);

		emit SubscriptionForceCancelled(uuid);
	}


    function getSubscription(bytes16 uuid) 
        external 
        view 
        override 
        returns (Subscription memory) 
    {
        return subscriptions[uuid];
    }

	function updateMaxAmount(
		bytes16 uuid, 
		address from, 
		address tokenAddress, 
		uint256 newMaxAmount, 
		uint256 nonce, 
		Signature calldata signature, 
		GasRefund calldata gasRefundData
	) external override onlyOwner nonReentrant gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, uuid, from, tokenAddress, true, 61000) {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (from != subscription.signer) revert InvalidSigner();

		_consumeNonce(subscription.signer, nonce);

		if (!validateSignature(
			abi.encode(
				UPDATE_MAX_AMOUNT_TYPEHASH,
				uuid,
				newMaxAmount,
				nonce
			),
			subscription.signer,
			signature
		)) revert InvalidSignature();

		// Bounded raise: newMax <= currentPaymentAmount * 3. 
		// MAX_INCREASE_FACTOR_BPS; phishing protection against "trick the user into
		// approving an absurd jump". Larger jumps require multiple txs across periods.
		 if (newMaxAmount > subscription.maxAmount) {
			uint256 maxAllowed = (uint256(subscription.maxAmount) * MAX_INCREASE_FACTOR_BPS) / FEE_DENOMINATOR;
			if (newMaxAmount > maxAllowed) revert MaxIncreaseExceeded();
		} else {
			// Decrease: floor at current cycle's already-billed amount so this tx's gas
			// refund (which adds to currentPaymentAmount) doesn't blow the cap.
			// Below that, the modifier would revert MaxAmountExceeded anyway.
			if (newMaxAmount <= subscription.currentPaymentAmount) revert MaxAmountBelowCurrent();
		}

		subscription.maxAmount = newMaxAmount;

		emit MaxAmountUpdated(uuid, newMaxAmount);
	}

	
	//////////////////// Pay-as-you-go subscription \\\\\\\\\\\\\\\\\\\\
 

	function createPayAsYouGoSubscription(
		Data calldata data,
		uint256 maxAmount,
		uint32 frequency,
		PermitParams calldata permitParams,
		bool permitSupported,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		SettleMode mode,
		Signature calldata signature,
		GasRefund calldata gasRefundData
	)
		external
		override
		onlyOwner
		nonReentrant
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, 65000)
	{
		// PAYG-style subscriptions must be either x402 receipt batches or merchant-signed
		// usage reports. There is no operator-direct PAYG path in this contract.
		if (mode != SettleMode.X402 && mode != SettleMode.MerchantReport) revert WrongSettleMode();

		uint256 nextPaymentDue = _createSubscription(
			data, maxAmount, frequency, permitParams, signature, permitSupported,
			organizationFee, referrerFee, sessionSigner, mode
		);

		emit SubscriptionCreated(
			data.uuid,
			data.from,
			data.to,
			data.tokenAddress,
			nextPaymentDue,
			permitParams.allowance,
			frequency,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			mode,
			sessionSigner
		);
	}

	// Cancel pay-as-you-go subscription. Marks as stopped; the final billing happens at
	// the next settleX402Batch / settleMerchantReport call, then the subscription is fully cancelled.
	function cancelPayAsYouGoSubscription(bytes16 uuid, Signature calldata signature) external override nonReentrant {
		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active || subscription.stopped) return;

		if (!validateSignature(
			abi.encode(
				CANCEL_SUBSCRIPTION_TYPEHASH,
				uuid
			),
			subscription.signer,
			signature
		)) revert InvalidSignature();

		subscription.stopped = true;

		emit SubscriptionStopped(uuid);
	}


	//////////////////// Batched settlement (x402 + merchant-report) \\\\\\\\\\\\\\\\\\\\

	/// @notice Settle a batch of x402 receipts via Merkle-root commitment. The contract only
	///         stores the root (one SSTORE regardless of receipt count); per-receipt verification
	///         happens off-chain via merkle-proof reconstruction from the emitted root.
	/// @dev `data.amount` is the caller-asserted total of the receipt set. 
	function settleX402Batch(
		Data calldata data,
		uint32 frequency,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		uint64 firstNonce,
		uint64 lastNonce,
		bytes32 receiptsMerkleRoot,
		GasRefund calldata gasRefundData
	)
		external
		override
		onlyOwner
		nonReentrant
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, 15000)
	{
		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.X402) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert SettleTooEarly();
		// Monotonic-greater nonce: relayer may skip past burned/lost receipts by submitting a
		// later batch. Replay is prevented by the unconditional advance below; the user's
		// attestation bounds what's settleable.
		if (firstNonce < subscription.nextNonce || lastNonce < firstNonce) revert InvalidNonceRange();

		_verifySubscriptionDigest(subscription, data, frequency, organizationFee, referrerFee, sessionSigner);

		// Advance the nonce window past this batch.
		subscription.nextNonce = lastNonce + 1;

		_settle(subscription, data, data.amount, feeBps, organizationFee, referrerFee);

		// Fresh window starts now — prevents dust-attack draining of the cap.
		subscription.nextPaymentDue = block.timestamp + frequency;

		uint256 remainingAllowance = subscription.stopped
			? 0
			: factory.getRemainingReservation(subscription.signer, data.uuid);

		emit X402BatchSettled(
			data.uuid,
			subscription.signer,
			data.tokenAddress,
			receiptsMerkleRoot,
			firstNonce,
			lastNonce,
			data.amount,
			subscription.nextPaymentDue,
			remainingAllowance
		);

		// Final-billing path: if cancel was requested off-chain, this batch terminates the sub.
		if (subscription.stopped) {
			// Manual gas refund BEFORE deletion — the modifier's later refundGas will hit
			// `!active` after deletion and return immediately.
			refundGas(170000, gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, subscription.signer, data.tokenAddress, true);
			factory.cancelStream(subscription.signer, data.uuid);
			delete(subscriptions[data.uuid]);
			emit SubscriptionCancelled(data.uuid);
		}
	}

	/// @notice Settle a single merchant-signed usage report. Supports EIP-1271 (Safe / smart wallets).
	function settleMerchantReport(
		Data calldata data,
		uint32 frequency,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		address sessionSigner,
		UsageReport calldata report,
		bytes calldata merchantSig,
		GasRefund calldata gasRefundData
	)
		external
		override
		onlyOwner
		nonReentrant
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, data.from, data.tokenAddress, true, 10000)
	{
		Subscription storage subscription = subscriptions[data.uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (subscription.mode != SettleMode.MerchantReport) revert WrongSettleMode();
		if (block.timestamp < subscription.nextPaymentDue) revert SettleTooEarly();
		if (data.from != subscription.signer) revert InvalidSigner();

		_verifySubscriptionDigest(subscription, data, frequency, organizationFee, referrerFee, sessionSigner);

		// Report integrity
		if (report.uuid != data.uuid) revert AmountMismatch();
		if (report.amount != data.amount) revert AmountMismatch();
		// Monotonic-greater nonce (parity with x402): relayer can skip past a missed report.
		if (report.nonce < subscription.nextNonce) revert InvalidNonceRange();
		if (block.timestamp > report.expiry) revert PayloadExpired();

		// Merchant signature — EOA (ECDSA) AND EIP-1271 (smart accounts) supported.
		bytes32 reportDigest = _hashTypedDataV4(keccak256(abi.encode(
			USAGE_REPORT_TYPEHASH,
			report.uuid,
			report.nonce,
			report.expiry,
			report.amount,
			report.dataHash
		)));
		if (!SignatureChecker.isValidSignatureNow(data.to, reportDigest, merchantSig)) {
			revert MerchantSignatureInvalid();
		}

		// Advance nonce past this report.
		subscription.nextNonce = report.nonce + 1;

		_settle(subscription, data, data.amount, feeBps, organizationFee, referrerFee);

		subscription.nextPaymentDue = block.timestamp + frequency;

		uint256 remainingAllowance = subscription.stopped
			? 0
			: factory.getRemainingReservation(subscription.signer, data.uuid);

		emit MerchantReportSettled(
			data.uuid,
			subscription.signer,
			data.tokenAddress,
			report.nonce,
			report.amount,
			report.expiry,
			report.dataHash,
			subscription.nextPaymentDue,
			remainingAllowance
		);

		if (subscription.stopped) {
			refundGas(160000, gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, data.uuid, subscription.signer, data.tokenAddress, true);
			factory.cancelStream(subscription.signer, data.uuid);
			delete(subscriptions[data.uuid]);
			emit SubscriptionCancelled(data.uuid);
		}
	}

	// verifyReceiptInBatch removed — on-chain Merkle-root storage removed for parity with Solana.
	// Off-chain receipt reconstruction uses the X402BatchSettled event log.


	//////////////////// Session signer rotation \\\\\\\\\\\\\\\\\\\\

	/// @notice Rotate the subscription's session signer. Recomputes the create-time digest with
	///         the new signer and rewrites `subscription.digest` — the new signer is then the
	///         only one whose recompute matches at settle time. Authorized by the subscriber
	///         via EIP-712 + nonce.
	///
	/// Optional atomic settle: when `doAtomicSettle == true`, the call also settles a final
	/// x402 batch under the OLD session signer in the same tx, bypassing the period guard
	/// (the subscriber's signature on the rotation is itself the authorization; nonce advance
	/// still prevents replay). Use this when the relayer holds receipts signed by the old key
	/// that would otherwise be invalidated by the rotation.
	function rotateSessionSigner(
		bytes16 uuid,
		Data calldata data,
		uint32 frequency,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee,
		uint16 feeBps,
		address oldSessionSigner,
		address newSessionSigner,
		uint256 nonce,
		Signature calldata userSig,
		RotateSettleArgs calldata settle,
		bool doAtomicSettle,
		GasRefund calldata gasRefundData
	)
		external
		override
		onlyOwner
		nonReentrant
	{
		// Manual gas-refund (no modifier) because plain and atomic-settle paths have very
		// different off-body envelopes (cold vs warm refundGas SLOADs) — see the overhead
		// constants at the top of the file. We capture initialGas here and refund per-branch.
		uint256 initialGas = gasleft();

		Subscription storage subscription = subscriptions[uuid];
		if (!subscription.active) revert SubscriptionNotActive();
		if (data.from != subscription.signer) revert InvalidSigner();

		// 1. Verify the OLD digest matches the stored one (with `oldSessionSigner`).
		_verifySubscriptionDigest(subscription, data, frequency, organizationFee, referrerFee, oldSessionSigner);

		// 2. Verify the subscriber's EIP-712 signature on the rotation message.
		_consumeNonce(data.from, nonce);
		if (!validateSignature(
			abi.encode(ROTATE_SESSION_SIGNER_TYPEHASH, uuid, newSessionSigner, nonce),
			data.from,
			userSig
		)) revert InvalidSignature();

		// 3. Optional atomic settle (x402 only — merchant report needs the merchant sig path).
		if (doAtomicSettle) {
			if (subscription.mode != SettleMode.X402) revert WrongSettleMode();
			if (settle.firstNonce < subscription.nextNonce || settle.lastNonce < settle.firstNonce) {
				revert InvalidNonceRange();
			}

			// User attestation REQUIRED — it's the proof of intent that lets us bypass the
			// period guard. Bound to the OLD signer's batch summary.
			bytes32 attDigest = _hashTypedDataV4(keccak256(abi.encode(
				BATCH_ATTESTATION_TYPEHASH,
				uuid,
				settle.firstNonce,
				settle.lastNonce,
				settle.amount,
				settle.merkleRoot
			)));
			if (!SignatureChecker.isValidSignatureNow(subscription.signer, attDigest, settle.userAttestation)) {
				revert UserAttestationInvalid();
			}

			subscription.nextNonce = settle.lastNonce + 1;

			// Build a Data calldata-equivalent in memory so _settle can route funds with the
			// caller-asserted batch total.
			Data memory settleData = Data({
				from: data.from,
				to: data.to,
				tokenAddress: data.tokenAddress,
				uuid: uuid,
				amount: settle.amount
			});
			_settleMem(subscription, settleData, settle.amount, feeBps, organizationFee, referrerFee);

			subscription.nextPaymentDue = block.timestamp + frequency;

			uint256 remainingAllowance = subscription.stopped
				? 0
				: factory.getRemainingReservation(subscription.signer, uuid);

			emit X402BatchSettled(
				uuid,
				subscription.signer,
				data.tokenAddress,
				settle.merkleRoot,
				settle.firstNonce,
				settle.lastNonce,
				settle.amount,
				subscription.nextPaymentDue,
				remainingAllowance
			);

			// If the user cancelled the sub before this rotation, the atomic settle is its
			// final billing — close the sub and emit. No new digest to write (the sub is gone).
			if (subscription.stopped) {
				// Manual gas refund BEFORE deletion — the modifier's later refundGas would
				// hit `!subscription.active` and early-return without refunding.
				refundGas(190_000, gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, uuid, subscription.signer, data.tokenAddress, true);
				factory.cancelStream(subscription.signer, uuid);
				delete(subscriptions[uuid]);
				emit SubscriptionCancelled(uuid);
				// No need to emit the rotation event in this case — the sub is cancelled and the session signer is irrelevant going forward.
				return;
			}
		}

		// 4. Recompute the NEW digest with the new signer and write to storage.
		bytes32 newDigest = _hashTypedDataV4(keccak256(abi.encode(
			CREATE_SUBSCRIPTION_TYPEHASH,
			data.to,
			data.tokenAddress,
			frequency,
			uuid,
			organizationFee.organization,
			referrerFee.referrer,
			referrerFee.feeBps,
			referrerFee.deadline,
			newSessionSigner,
			uint8(subscription.mode)
		)));
		subscription.digest = newDigest;

		emit SessionSignerRotated(uuid, oldSessionSigner, newSessionSigner, doAtomicSettle);

		// Manual gas refund — overhead differs by branch:
		// atomic path is cheaper because _settleMem already warmed the factory's SLOAD slots.
		uint256 overhead = doAtomicSettle ? ROTATE_ATOMIC_OVERHEAD : ROTATE_PLAIN_OVERHEAD;
		uint256 gasUsed = initialGas - gasleft() + 23000 + overhead;
		refundGas(gasUsed, gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, uuid, subscription.signer, data.tokenAddress, true);
	}

	// Memory variant of _settle used by the rotation-with-atomic-settle path (the rotation
	// signature has `Data calldata data` but we need to override `data.amount` with the batch
	// total; passing a memory copy avoids changing _settle's signature for the common case).
	function _settleMem(
		Subscription storage subscription,
		Data memory data,
		uint256 amount,
		uint16 feeBps,
		OrganizationFee calldata organizationFee,
		ReferrerFee calldata referrerFee
	) internal returns (uint256 remainingAllowance) {
		if (amount == 0) revert ZeroAmount();
		if (amount >= subscription.maxAmount) revert MaxAmountExceeded();

		remainingAllowance = factory.getRemainingReservation(subscription.signer, data.uuid);
		if (remainingAllowance <= amount) revert InsufficientAllowance();

		(uint256 feeAmount, uint256 organizationFeeAmount, uint256 referrerFeeAmount) =
			calculateFee(amount, feeBps, organizationFee, referrerFee);

		uint256 remainingAmount = amount - feeAmount - organizationFeeAmount - referrerFeeAmount;

		factory.fetchFundsFromProxy(subscription.signer, data.uuid, amount);

		factory.transferTo(data.tokenAddress, owner, feeAmount);

		if (organizationFeeAmount > 0) {
			factory.transferTo(data.tokenAddress, organizationFee.organization, organizationFeeAmount);
		}

		if (referrerFeeAmount > 0) {
			factory.transferTo(data.tokenAddress, referrerFee.referrer, referrerFeeAmount);
		}

		factory.transferTo(data.tokenAddress, data.to, remainingAmount);

		subscription.currentPaymentAmount = amount;
	}

	// skipNonce removed — the nonce check is now `firstNonce >= subscription.nextNonce` (loose),
	// so the relayer can naturally skip past lost receipts by submitting a later batch.

	/// @notice Returns the next valid x402 / merchant-report nonce for a subscription.
	function getNextNonce(bytes16 uuid) external view override returns (uint64) {
		return subscriptions[uuid].nextNonce;
	}

	/// @notice Full subscription state in one call (intended for backend resync after a crash).
	/// @dev sessionSigner is no longer stored on-chain — track it via the event log
	///      (SubscriptionCreated + SessionSignerRotated).
	function getSubscriptionState(bytes16 uuid) external view override returns (
		address signer,
		uint64 nextNonce,
		uint256 nextPaymentDue,
		uint256 maxAmount,
		uint256 currentPaymentAmount,
		bool active,
		bool stopped,
		SettleMode mode
	) {
		Subscription storage s = subscriptions[uuid];
		return (
			s.signer,
			s.nextNonce,
			s.nextPaymentDue,
			s.maxAmount,
			s.currentPaymentAmount,
			s.active,
			s.stopped,
			s.mode
		);
	}

	
	//////////////////// Allowance management \\\\\\\\\\\\\\\\\\\\

	function increaseAllowance(bytes16 uuid, address tokenAddress, address signer, PermitParams calldata permitParams, GasRefund calldata gasRefundData) 
		external 
		override
		onlyOwner
		nonReentrant
		gasRefund(gasRefundData.gasPrice, gasRefundData.tokenPriceInWei, uuid, signer, tokenAddress, true, 42000)
	{

		Subscription storage subscription = subscriptions[uuid];
		if (subscription.active) {	
			if (signer != subscription.signer) revert InvalidSigner();

			// Update the payment stream with the new allowance
			factory.updatePaymentStream(subscription.signer, tokenAddress, uuid, QBitFlowProxyFactory.PermitParams({
				allowance: permitParams.allowance,
				deadline: permitParams.deadline,
				v: permitParams.signature.v,
				r: permitParams.signature.r,
				s: permitParams.signature.s
			}));

			emit AllowanceIncreased(permitParams.allowance, uuid);
		} else {
			revert SubscriptionNotActive();
		}
	}



	
	//////////////////// Other \\\\\\\\\\\\\\\\\\\\

	/**
	 * @dev Validates the EIP-712 signature for a given struct encoding
	 * @param structEncoding The ABI-encoded struct to validate the signature against
	 * @param signer The expected signer address
	 * @param signature The signature to validate
	 * @return True if the signature is valid and matches the signer, false otherwise
	 */
	function validateSignature(bytes memory structEncoding, address signer, Signature memory signature) internal view returns (bool) {
		bytes32 structHash = keccak256(structEncoding);
		bytes32 digest = _hashTypedDataV4(structHash);

		address recoveredSigner = ECDSA.recover(digest, signature.v, signature.r, signature.s);

		return recoveredSigner != address(0) && recoveredSigner == signer;
	}

	function getAvailableProxySpender(address user, address token) external onlyOwner view override returns (address) {
		// This function is used to get the available proxy spender for a user and token
		// It will return the first proxy that is not used for this tuple (user, token)
		address proxy = factory.getAvailableProxyForUser(user, token);
		return proxy;
	}


	function createNewProxy() external onlyOwner nonReentrant returns (address) {
		// This function is used to create a new proxy for a user-token pair
		// It will ensure that each user-token pair has a unique proxy
		address proxy = factory.createNewProxy();

		emit ProxyCreated(proxy);
		return proxy;
	}

	function getSpender(address user, bytes16 uuid) external onlyOwner view override returns (address) {
		// This function is used to get the current proxy spender for a user and subscription uuid
		return factory.getCurrentSpender(user, uuid);
	}
}
