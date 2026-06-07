// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

/// @title IPermit2 — minimal Uniswap Permit2 interface
/// @notice Subset of Permit2's AllowanceTransfer surface that QBitFlow relies on.
///         Canonical Permit2 deployment: `0x000000000022D473030F116dDEE9F6B43aC78BA3`
///         on all major chains (Ethereum, Base, Arbitrum, Optimism, Polygon, BNB,
///         Avalanche, etc.). Verify per-chain before deploying QBitFlow there.
/// @dev See https://github.com/Uniswap/permit2 for the full reference impl.
interface IPermit2 {
    /// @dev Single token-level permit. The user signs an EIP-712 message over this
    ///      struct (against Permit2's own domain) to grant `spender` an allowance.
    struct PermitDetails {
        address token;       // ERC20 token being permitted
        uint160 amount;      // max amount Permit2 may transfer for `spender`
        uint48 expiration;   // unix timestamp after which the allowance is invalid
        uint48 nonce;        // per-(owner, token, spender) nonce, monotonic
    }

    struct PermitSingle {
        PermitDetails details;
        address spender;     // who is allowed to call `transferFrom` for these tokens
        uint256 sigDeadline; // unix timestamp after which the signature is invalid
    }

    /// @notice Consume a user-signed PermitSingle, setting the allowance for
    ///         `permitSingle.spender` to `permitSingle.details.amount` on
    ///         `permitSingle.details.token` for `owner`.
    /// @dev Reverts if the signature is invalid, nonce is reused, or sigDeadline
    ///      has passed.
    function permit(address owner, PermitSingle memory permitSingle, bytes calldata signature) external;

    /// @notice Pull tokens via Permit2. `msg.sender` MUST be the spender previously
    ///         authorized via `permit(...)`.
    /// @dev Decrements Permit2's internal allowance for (from, token, msg.sender).
    function transferFrom(address from, address to, uint160 amount, address token) external;

    /// @notice View the current Permit2 allowance for (owner, token, spender).
    function allowance(address owner, address token, address spender)
        external
        view
        returns (uint160 amount, uint48 expiration, uint48 nonce);

    // ---- SignatureTransfer (one-shot transfer, witness-bound) ----

    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    /// @notice Single-use, witness-bound transfer. The sig is verified against
    ///         a PermitTransferFrom + witness EIP-712 digest (against Permit2's domain).
    ///         The witness binds arbitrary application data (e.g., destination,
    ///         feeBps, requestHash) so the spender can't modify those fields
    ///         post-signature.
    /// @dev `msg.sender` is implicitly bound via the EIP-712 hash — only the
    ///      intended spender can submit the sig.
    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;
}

/// @dev Permit2 is deployed deterministically at the same address on all major chains.
///      See the canonical-chain list at https://docs.uniswap.org/contracts/permit2/overview.
address constant PERMIT2_ADDRESS = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
