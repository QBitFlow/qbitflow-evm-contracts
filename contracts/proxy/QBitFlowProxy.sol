// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

import { IPermit2, PERMIT2_ADDRESS } from "../interfaces/IPermit2.sol";

/// @title QBitFlowProxy
/// @notice Minimal per-subscription spender. One proxy per subscription `uuid`,
///         deployed deterministically via CREATE2 by `QBitFlowProxyFactory`.
///         The proxy holds no state of its own; it exists purely to be a unique
///         Permit2 spender address so each subscription's allowance is physically
///         isolated from all other subscriptions' allowances.
/// @dev Per-sub allowance tracking lives on the main contract's `Subscription`
///      struct (specifically `currentCycleUsed` + `maxAmountPerCycle`). The
///      Permit2 allowance to THIS proxy IS the subscription's lifetime budget
///      cap — when exhausted, settles revert until the user signs a new
///      PermitSingle to top it up via `extendAllowance`.
/// @author QBitFlow Team
contract QBitFlowProxy {
    /// @notice The QBitFlowPaymentSystem contract that controls this proxy.
    ///         Set at deployment of the implementation (the factory passes the
    ///         main address through during clone deployment via immutable args
    ///         is not possible with Clones — so the proxy reads `main` from its
    ///         own constructor when the implementation is first created. Clones
    ///         inherit the immutable value since immutables live in bytecode).
    address public immutable main;

    error OnlyMain();

	error Overflow();

    modifier onlyMain() {
        if (msg.sender != main) revert OnlyMain();
        _;
    }

    constructor(address _main) {
        main = _main;
    }

    /// @notice Consume a user-signed Permit2 PermitSingle, registering THIS proxy
    ///         as the authorized Permit2 spender for `(user, permit.details.token)`.
    /// @dev `permit.spender` MUST equal `address(this)` — the off-chain backend
    ///      computes the proxy address deterministically and the user signs with
    ///      that address as the spender. We don't validate it here because
    ///      Permit2's `permit()` does (the PermitSingle's spender is part of the
    ///      EIP-712 hash; a mismatch fails signature verification).
    function reserve(
        IPermit2.PermitSingle calldata permit,
        address user,
        bytes calldata signature
    ) external onlyMain {
        IPermit2(PERMIT2_ADDRESS).permit(user, permit, signature);
    }

    /// @notice Pull `amount` of `token` from `user` to `recipient` via Permit2.
    /// @dev Permit2 verifies that `msg.sender` (this proxy) matches the spender
    ///      from the corresponding PermitSingle and that allowance + expiration
    ///      are valid. Decrements the per-spender allowance by `amount`.
    function pull(address token, address user, address recipient, uint256 amount)
        external
        onlyMain
    {
		if (amount > type(uint160).max) revert Overflow();
        IPermit2(PERMIT2_ADDRESS).transferFrom(user, recipient, uint160(amount), token);
    }
}
