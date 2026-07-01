// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title MockPermit2
/// @notice Minimal Permit2-compatible mock for the v2 test suite. Mirrors the
///         AllowanceTransfer surface of Uniswap's Permit2
///         (`0x000000000022D473030F116dDEE9F6B43aC78BA3`) that QBitFlowProxy uses.
/// @dev SIMPLIFIED — does NOT verify the user's EIP-712 signature on `permit()`.
///      Tests pass real Permit2 PermitSingle sigs from the user (so the off-chain
///      signing flow is exercised end-to-end), but this mock trusts the caller for
///      sig validation. For pre-mainnet audit, swap this for the real Permit2
///      deployed bytecode via `hardhat_setCode`.
/// @dev `transferFrom` IS realistic: enforces (owner, token, spender) allowance
///      bookkeeping and pulls real ERC20 funds. This is the safety property that
///      backs QBitFlow's per-sub isolation in tests.
contract MockPermit2 {
    struct PermitDetails {
        address token;
        uint160 amount;
        uint48 expiration;
        uint48 nonce;
    }

    struct PermitSingle {
        PermitDetails details;
        address spender;
        uint256 sigDeadline;
    }

    struct PackedAllowance {
        uint160 amount;
        uint48 expiration;
        uint48 nonce;
    }

    error InsufficientAllowance(uint160 amount);
    error AllowanceExpired(uint48 expiration);
    error InvalidNonce();
    error SignatureExpired(uint256 sigDeadline);

    // allowance[user][token][spender] = packed allowance state.
    mapping(address => mapping(address => mapping(address => PackedAllowance))) public _allowance;

    /// @notice Set a new allowance for (msg.sender's user, token, spender).
    /// @dev Mock simplification: signature is NOT verified. Tests use real
    ///      EIP-712 sigs externally so the off-chain flow is exercised.
    function permit(address owner, PermitSingle calldata permitSingle, bytes calldata /*signature*/) external {
        if (block.timestamp > permitSingle.sigDeadline) revert SignatureExpired(permitSingle.sigDeadline);

        PackedAllowance storage a = _allowance[owner][permitSingle.details.token][permitSingle.spender];
        if (permitSingle.details.nonce != a.nonce) revert InvalidNonce();
        a.amount = permitSingle.details.amount;
        a.expiration = permitSingle.details.expiration;
        unchecked { a.nonce = a.nonce + 1; }
    }

    /// @notice Pull `amount` of `token` from `from` to `to`. Caller must be the
    ///         spender authorized via a prior `permit()` call for this (from, token).
    function transferFrom(address from, address to, uint160 amount, address token) external {
        PackedAllowance storage a = _allowance[from][token][msg.sender];

        if (block.timestamp > a.expiration) revert AllowanceExpired(a.expiration);
        if (amount > a.amount) revert InsufficientAllowance(a.amount);

        unchecked { a.amount = a.amount - amount; }

        SafeERC20.safeTransferFrom(IERC20(token), from, to, amount);
    }

    function allowance(address owner, address token, address spender)
        external view returns (uint160, uint48, uint48)
    {
        PackedAllowance storage a = _allowance[owner][token][spender];
        return (a.amount, a.expiration, a.nonce);
    }

    // ---- SignatureTransfer (one-shot, witness-bound) ----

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

    /// @dev Per-owner nonce bitmap for SignatureTransfer. Each nonce is single-use.
    mapping(address => mapping(uint256 => bool)) public _sigTransferNonceUsed;

    error InvalidAmount(uint256 maxAmount);
    error NonceAlreadyUsed();

    /// @notice Witness-bound one-shot transfer. Sig verification is stubbed (test mock);
    ///         tests pass real Permit2 sigs so the off-chain flow is exercised end-to-end.
    /// @dev `transferDetails.requestedAmount` must be ≤ `permit.permitted.amount`.
    ///      Nonce is single-use and consumed after a successful call.
    function permitWitnessTransferFrom(
        PermitTransferFrom memory permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 /*witness*/,
        string calldata /*witnessTypeString*/,
        bytes calldata /*signature*/
    ) external {
        if (block.timestamp > permit.deadline) revert SignatureExpired(permit.deadline);
        if (transferDetails.requestedAmount > permit.permitted.amount) {
            revert InvalidAmount(permit.permitted.amount);
        }
        if (_sigTransferNonceUsed[owner][permit.nonce]) revert NonceAlreadyUsed();
        _sigTransferNonceUsed[owner][permit.nonce] = true;

        SafeERC20.safeTransferFrom(
            IERC20(permit.permitted.token),
            owner,
            transferDetails.to,
            transferDetails.requestedAmount
        );
    }
}
