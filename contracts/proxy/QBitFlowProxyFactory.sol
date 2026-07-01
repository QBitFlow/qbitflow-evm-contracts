// SPDX-License-Identifier: MPL 2.0
pragma solidity ^0.8.35;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { QBitFlowProxy } from "./QBitFlowProxy.sol";

/// @title QBitFlowProxyFactory
/// @notice Deploys per-subscription `QBitFlowProxy` clones via CREATE2, keyed by
///         the subscription `uuid`. Backend predicts the proxy address ahead of
///         time so the user signs a Permit2 PermitSingle for the right spender
///         before the sub creation tx is submitted.
/// @dev v2 redesign — strictly per-sub. No per-(user, token) pooling, no
///      reservation tracking, no available-proxy lookup. Each subscription's
///      proxy is one clone whose address is determined entirely by its `uuid`.
/// @author QBitFlow Team
contract QBitFlowProxyFactory {
    /// @notice The QBitFlowPaymentSystem contract authorized to call `createProxy`.
    address public immutable main;

    /// @notice The QBitFlowProxy implementation that all clones delegate to.
    ///         Constructed with `main` baked into its immutable storage so
    ///         clones inherit the same value via bytecode.
    address public immutable implementation;

    error OnlyMain();

    modifier onlyMain() {
        if (msg.sender != main) revert OnlyMain();
        _;
    }

    constructor(address _main) {
        main = _main;
        implementation = address(new QBitFlowProxy(_main));
    }

    /// @notice Deploy the per-sub proxy clone for `uuid`. Reverts if already
    ///         deployed (CREATE2 collision); the main contract is responsible
    ///         for checking EXTCODESIZE on the predicted address first and
    ///         skipping deployment when a previous (cancelled) sub left one.
    function createProxy(bytes16 uuid) external onlyMain returns (address) {
        return Clones.cloneDeterministic(implementation, bytes32(uuid));
    }

    /// @notice Pure off-chain helper: compute the proxy address for `uuid`
    ///         without deploying it. Backend uses this to know the spender
    ///         address before constructing the Permit2 PermitSingle for the
    ///         user to sign.
    function predictProxy(bytes16 uuid) external view returns (address) {
        return Clones.predictDeterministicAddress(
            implementation,
            bytes32(uuid),
            address(this)
        );
    }

    /// @notice Returns true iff `candidate` is the CREATE2 prediction for `uuid`.
    ///         Replaces v1's `getFactory()` self-attestation (which was
    ///         spoofable). Unspoofable: anyone can recompute the address from
    ///         (implementation, uuid, factory address) and compare.
    function isOwnProxy(address candidate, bytes16 uuid) external view returns (bool) {
        return candidate == Clones.predictDeterministicAddress(
            implementation,
            bytes32(uuid),
            address(this)
        );
    }
}
