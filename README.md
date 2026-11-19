# QBitFlow Payment System - EVM Smart Contracts

[![License: MPL 2.0](https://img.shields.io/badge/License-MPL%202.0-brightgreen.svg)](https://opensource.org/licenses/MPL-2.0)
[![Solidity](https://img.shields.io/badge/Solidity-^0.8.35-blue.svg)](https://docs.soliditylang.org/)
[![Version](https://img.shields.io/badge/Contracts-v2-orange.svg)](#)
[![Permit2](https://img.shields.io/badge/Permit2-routed-9cf.svg)](https://github.com/Uniswap/permit2)

> Non-custodial payment and subscription infrastructure for Ethereum and EVM-compatible chains

🌐 **Website:** [qbitflow.app](https://qbitflow.app)

> **New deployment (v2).** EVM contracts are immutable — there is no in-place upgrade path — so **v2 is deployed to a brand-new address**, separate from v1. The v2 addresses are 
> - testnet: [`0x4d6050Ba4242812F25C75DFE4e8793ACb5a46D3A`](https://etherscan.io/address/0x4d6050Ba4242812F25C75DFE4e8793ACb5a46D3A). 
> - mainnet: [`0x493D81F1D75b5EB27fEBAa3194597f60a82AbfC9`](https://etherscan.io/address/0x493D81F1D75b5EB27fEBAa3194597f60a82AbfC9). 

> _v1 ran at and remains independent_
> - testnet: [`0xb81f97c51f011728516ccB42Ea5e810Cf266B3bb`](https://sepolia.etherscan.io/address/0xb81f97c51f011728516ccB42Ea5e810Cf266B3bb) 
> - mainnet: [`0x843D775050522739c0b8F8c832549F81C2151E0C`](https://etherscan.io/address/0x843D775050522739c0b8F8c832549F81C2151E0C)

## 📋 Overview

QBitFlow is a decentralized payment system for **non-custodial** one-time payments and recurring subscriptions on EVM chains. Users pay in ERC20 tokens **without holding ETH** for gas, via a token-denominated gas-refund mechanism. v2 is the reference implementation kept at feature/security/flow parity with the [Solana program](../sol) (see [Cross-Chain Parity](#-cross-chain-parity)).

### What changed in v2

- 🧩 **Per-subscription proxies** — each subscription gets its own `CREATE2` proxy (keyed by `uuid`) for **strict allowance isolation** (v1 pooled allowances per `(user, token)`).
- 🔁 **Uniform Permit2 routing** — all ERC20 transfers go through [Permit2](https://github.com/Uniswap/permit2), so **any ERC20** works (ERC-2612 or not).
- 🔒 **`maxAmountPerCycle` in the signed digest** — closes a v1 trust gap where the per-cycle cap wasn't user-committed.
- 📊 **Per-cycle accounting** via `currentCycleUsed` (replaces v1's `currentPaymentAmount`).
- ⛽ **`tx.gasprice` gas refund** — the operator is no longer trusted to report the gas price.
- 🧾 **Three settlement modes** — `Regular`, `X402`, `MerchantX402` (PAYG via off-chain receipt batches).
- ➕ **`extendAllowance`** (replaces `increaseAllowance`) and **two-directional `updateMaxAmountPerCycle`** (was increase-only).

### Key Features

- ✅ **Non-Custodial** — funds move only via the Permit2 allowance the user signed; the contract never custodies balances.
- 💰 **One-Time Payments** — native ETH, trustless Permit2-witness ERC20, or vanilla x402 (EIP-3009).
- 🔄 **Recurring Subscriptions** (`Regular`) — fixed cadence, per-cycle cap.
- ⚡ **Pay-As-You-Go** (`X402` / `MerchantX402`) — off-chain micropayments settled on-chain in **nonce-sequenced merkle-root batches**.
- 🎫 **Permit2 + EIP-712** — signed approvals and signed consent for every state-changing operation.
- 💸 **Gasless for Users** — operator pays ETH gas, reimbursed in tokens, hard-capped by `MAX_GAS_REFUND_WEI`.
- 🏢 **Layered Fees** — platform + optional **referral** (a slice of the platform fee) + optional **organization** fee, with strict recipient-distinctness checks.
- 🔑 **Session-Signer Rotation** — rotate off-chain receipt-signing keys, optionally settling a final batch atomically.
- 🔐 **Two-Key Admin** — owner + cosigner rotation, nonce-protected.

## 🧭 Settlement Modes

The mode is chosen at `createSubscription` and is **immutable** (committed into the user-signed digest).

| Mode | Settled via | First bill | Receipt signer |
|------|-------------|------------|----------------|
| **Regular** | `executeSubscription` | **Immediately** at creation (cycle 1 billed in-body) | n/a (operator triggers when due) |
| **X402** | `settleX402Batch` | Deferred by one `frequency` | Subscriber (or delegated `sessionSigner`) |
| **MerchantX402** | `settleMerchantX402Batch` | Deferred by one `frequency` | **Merchant** (merkle leaves are merchant-signed usage reports) |

## 🏗️ Architecture

```
                ┌─────────────────────────────┐
                │   QBitFlowPaymentSystem      │  ← all payment / subscription logic,
                │   (EIP-712, ReentrancyGuard) │    fee math, digest verification, gas refund
                └───────────────┬─────────────┘
                                │ deploys (immutable)
                ┌───────────────▼─────────────┐
                │   QBitFlowProxyFactory       │  ← CREATE2 per-sub clones keyed by uuid
                └───────────────┬─────────────┘
                                │ cloneDeterministic(uuid)
                ┌───────────────▼─────────────┐        ┌──────────────┐
                │   QBitFlowProxy (per uuid)   │───────▶│   Permit2    │
                │   reserve() / pull()         │        │ (allowances) │
                └─────────────────────────────┘        └──────────────┘
```

### `QBitFlowPaymentSystem.sol`
The main contract. Handles one-time payments, the full subscription lifecycle, fee distribution, EIP-712 digest verification, nonce replay protection, the gas-refund modifier, and owner/cosigner rotation. Deploys the factory in its constructor and holds it as an `immutable`.

### `QBitFlowProxyFactory.sol`
Deploys one `QBitFlowProxy` clone per subscription `uuid` via `CREATE2` (`Clones.cloneDeterministic`). The address is fully determined by `uuid`, so the backend can **predict it off-chain** (`predictProxy`) and have the user sign a Permit2 `PermitSingle` for the right spender before the create tx. `isOwnProxy(candidate, uuid)` is an unspoofable membership check (recompute-and-compare).

### `QBitFlowProxy.sol`
A minimal, stateless per-subscription spender. It exists only to be a **unique Permit2 spender address**, so each subscription's allowance is physically isolated from every other's. `reserve()` consumes the user's Permit2 `PermitSingle`; `pull()` moves tokens via `Permit2.transferFrom`. The Permit2 allowance to this proxy **is** the subscription's lifetime budget cap.

## 📊 Contract Flow Diagrams

### One-Time Token Payment (`processTokenPayment` — trustless)
```
User signs ONE Permit2 SignatureTransfer + witness (binds merchant, amount, fees, gas, uuid)
        ↓ operator submits processTokenPayment
        ↓ pull data.amount (service + gasAmount) via Permit2 witness transfer
        ↓ carve out gasAmount → owner ; split remainder (calculateFee)
        ↓ platform fee → owner ; referral → referrer ; org → organization ; remainder → merchant
        ↓ emit PaymentProcessed
```

### Subscription Creation (`Regular`)
```
User signs EIP-712 CREATE_SUBSCRIPTION digest (binds recipients, referral terms, cap, mode, sessionSigner) + Permit2 PermitSingle
        ↓ operator submits createSubscription
        ↓ verify digest ; deploy CREATE2 proxy for uuid (if absent) ; proxy.reserve(permit)
        ↓ store minimal Subscription (signer, mode, caps, digest)
        ↓ BILL CYCLE 1 in-body (pull via proxy, split, gas refund)
        ↓ nextPaymentDue = now + frequency ; emit ProxyDeployed + SubscriptionCreated
```
*PAYG modes skip the in-body first bill — usage accrues off-chain.*

### PAYG Batch Settlement (`X402` / `MerchantX402`)
```
Operator → settleX402Batch / settleMerchantX402Batch
        ↓ mode binding + digest re-verify (rebuilt from caller params)
        ↓ require block.timestamp >= nextPaymentDue   (one settle per period; anti dust-drain)
        ↓ require firstNonce >= nextNonce && lastNonce >= firstNonce
        ↓ require currentCycleUsed + amount <= maxAmountPerCycle
        ↓ pull amount via proxy ; split 4-way ; gas refund ; nextNonce = lastNonce + 1
        ↓ currentCycleUsed = amount + gasRefund ; nextPaymentDue = now + frequency
        ↓ emit X402BatchSettled / MerchantX402BatchSettled
        ↓ if stopped: final bill done → emit SubscriptionCancelled → close
```

### Session-Signer Rotation (optional atomic settle)
```
Subscriber (X402) / Merchant (MerchantX402) signs EIP-712 rotate digest (+ batch attestation if atomic)
        ↓ verify rotate digest with OLD signer + nonce
        ↓ if doAtomicSettle: bypass period guard (attestation authorizes), CUMULATIVE cap,
          advance nonce + nextPaymentDue, settle final batch
        ↓ rewrite subscription.digest with NEW sessionSigner ; emit SessionSignerRotated
```

## 🔧 Installation

### Prerequisites
- Node.js >= 18
- Hardhat (via `@nomicfoundation/hardhat-toolbox`)
- Solidity 0.8.35 (compiled with `viaIR`, optimizer 200 runs, EVM version `cancun`)

### Setup

```bash
npm install

# Compile (auto-prints contract sizes; build fails if any contract > 24,576 bytes)
npx hardhat compile

# Run the test suite (against a local Permit2 mock)
npm test

# Local deployment
npx hardhat node
npm run deploy-test <cosigner-address>
```

> **Test note:** `MIN_FREQUENCY` is temporarily lowered to `60` seconds in the source for the test suite (production value is **1 hour**). Restore it before deploying.

## 📝 Smart Contract API

Shared types (see `IQBitFlowPaymentSystem.sol`):

```solidity
struct Data { bytes16 uuid; address from; address payable to; address tokenAddress; uint256 amount; }
struct Fee  { uint16 platformFeeBps; OrganizationFee organizationFee; ReferrerFee referrerFee; }
struct OrganizationFee { address payable organization; uint16 feeBps; }
struct ReferrerFee     { address payable referrer; uint16 feeBps; uint256 deadline; } // cut OF the platform fee
struct Amounts { uint256 platformFeeAmount; uint256 orgFeeAmount; uint256 referralFeeAmount; uint256 merchantAmount; }
struct Signature { uint8 v; bytes32 r; bytes32 s; }
```

### One-Time Payments

```solidity
// Native ETH — operator (owner) EIP-712 signature authorizes the fee split.
function processPayment(address payable merchant, bytes16 uuid, Fee calldata fees,
                        uint256 deadline, Signature calldata ownerSignature) external payable;

// ERC20 (trustless) — user's ONE Permit2 witness signature binds merchant, amount, fees, gas slice, uuid.
function processTokenPayment(Data calldata data, Fee calldata fees, uint256 gasAmount,
                             Permit2WitnessData calldata permitData, uint256 tokenPriceInWei) external;

// ERC20 (vanilla x402, EIP-3009) — TRUSTED-MERCHANT path; any x402 client, no QBitFlow SDK.
function processX402PaymentExact(Data calldata data, Fee calldata fees, uint256 gasAmount,
                                 Eip3009Auth calldata auth, bytes32 requestHash, uint256 tokenPriceInWei) external;

// Owner recovery for an x402 auth that was front-run straight to the token (funds stranded in contract).
function rescueX402(Data calldata data, Fee calldata fees, uint256 gasAmount, bytes32 requestHash) external;
```

### Subscriptions

```solidity
function createSubscription(SubTerms calldata terms, uint256 tokenPriceInWei) external;
function executeSubscription(Data calldata data, uint32 frequency, Fee calldata fees, uint256 tokenPriceInWei) external; // Regular

function settleX402Batch(Data calldata data, uint32 frequency, Fee calldata fees, address sessionSigner,
                         uint64 firstNonce, uint64 lastNonce, bytes32 receiptsMerkleRoot, uint256 tokenPriceInWei) external;
function settleMerchantX402Batch(/* identical signature; sub must be MerchantX402 */) external;

function rotateSessionSigner(bytes16 uuid, Data calldata data, uint32 frequency, Fee calldata fees,
                             address oldSessionSigner, address newSessionSigner, uint256 nonce,
                             Signature calldata userSig, RotateSettleArgs calldata settle,
                             bool doAtomicSettle, uint256 tokenPriceInWei) external;        // X402 — subscriber-authorized
function rotateMerchantSigner(/* identical; merchant-authorized via data.to */) external;  // MerchantX402

function cancelSubscription(bytes16 uuid, Signature calldata signature) external;              // Regular; rejects overdue
function cancelPayAsYouGoSubscription(bytes16 uuid, Signature calldata signature) external;    // PAYG; marks stopped
function forceCancelSubscription(bytes16 uuid) external;                                       // owner-only escape hatch

function updateMaxAmountPerCycle(Data calldata data, uint32 frequency, OrganizationFee calldata organizationFee,
                                 ReferrerFee calldata referrerFee, address sessionSigner, uint256 newMaxAmountPerCycle,
                                 uint256 nonce, Signature calldata signature, uint256 tokenPriceInWei) external;
function extendAllowance(bytes16 uuid, Permit2Data calldata permit2Data, uint256 tokenPriceInWei) external;
```

### Views & Admin

```solidity
function getSubscription(bytes16 uuid) external view returns (Subscription memory); // sessionSigner via event log
function getNextNonce(bytes16 uuid) external view returns (uint64);
function getProxyAddress(bytes16 uuid) external view returns (address);
function nonceOf(address signer) external view returns (uint256);
function ownerAddress() external view returns (address);
function cosignerAddress() external view returns (address);

function updateOwner(address newOwner, uint256 nonce, Signature calldata cosignerSig) external;     // onlyOwner + cosigner sig
function updateCosigner(address newCosigner, uint256 nonce, Signature calldata cosignerSig) external; // onlyOwner + cosigner sig
```

## 🧠 Key Design Decisions

These are the deliberate engineering choices behind v2.

### 1. Per-subscription CREATE2 proxies for allowance isolation
Each subscription gets its own proxy (deterministically derived from `uuid`), and the Permit2 allowance is granted to **that proxy alone**. So a compromise or over-spend on one subscription can never reach into another subscription's budget — the v1 model pooled allowances per `(user, token)`, which coupled unrelated subscriptions. The backend predicts the proxy address off-chain so the user signs the Permit2 `PermitSingle` for the exact spender before the create tx.

### 2. Uniform Permit2 routing — any ERC20
All ERC20 movement goes through Permit2 rather than ERC-2612 `permit()`, so tokens **without** EIP-2612 support work identically. The per-proxy Permit2 allowance doubles as the subscription's lifetime budget cap; when exhausted, settles revert until the user tops up via `extendAllowance` (which **replaces** the allowance, with the new total shown in the wallet).

### 3. Consent lives in a user-signed EIP-712 digest, re-verified every call
The `Subscription` struct is intentionally **minimal** (`signer`, `active`, `stopped`, `mode`, `nextNonce`, `nextPaymentDue`, `maxAmountPerCycle`, `currentCycleUsed`, `digest`). Fields that bind consent — merchant, token, frequency, organization, referrer + terms, `sessionSigner`, `mode`, and `maxAmountPerCycle` — are **not stored**; they are rebuilt from caller arguments and checked against the stored `digest` on every settle/rotate. Drift on any field reverts. **v2 fix:** `maxAmountPerCycle` is now in the digest, so the operator can't silently vary the cap.

**Fee rates are a bounded operator trust assumption.** The platform and organization fee bps are deliberately **not** in the digest: the operator passes them on every bill, so QBitFlow (whose pricing is volume-based) and organizations can change their rates over a subscription's life, in either direction, without every subscriber re-signing. What keeps this safe:
- **Hard caps on-chain:** platform ≤ 15 % (`MAX_FEE_PLATFORM_BPS`), organization ≤ 50 % (`MAX_FEE_ORGANIZATION_BPS`). No rate can send a whole bill to QBitFlow or the organization.
- **Fixed recipients:** merchant, organization and referrer are bound in the digest, and the platform fee always goes to `owner`, so changing a rate can't pay a new party.
- **Fixed referral terms:** a referrer can't be added or changed later.
- **The subscriber is unaffected:** fees are split out of the billed amount, which is bounded by the `maxAmountPerCycle` the subscriber signed.
- **Transparent:** every bill emits its full split (`Amounts`), so merchants can reconcile each payment.

The residual risk: within those caps, a compromised or malicious operator could shift part of each bill from the merchant to the fee recipients. Merchants trust QBitFlow for this (`SPEC.md` §0.1, `PARITY.md` P-61).

### 4. Session signer is tracked only via the event log
The current `sessionSigner` is committed in the digest, not stored as a field. Rotation rewrites the digest; off-chain readers reconstruct the active signer from `SubscriptionCreated` + `SessionSignerRotated` events. `MerchantX402` simply puts the merchant's key in that slot, so the same machinery covers merchant-attested PAYG.

### 5. PAYG batches commit a merkle root; detail stays off-chain
A batch's on-chain footprint is a `merkleRoot` + aggregate amount + nonce range (events only — no on-chain root storage). Nonces are **monotonic-greater** (`firstNonce >= nextNonce`), so the relayer may skip burned receipts but can never replay. `nextPaymentDue` advances to `now + frequency` on each settle, so a relayer can't stack settles in one window to drain the per-cycle cap.

### 6. Gas refund uses `tx.gasprice`, hard-capped, no owner knob
The operator pays ETH gas and is reimbursed in tokens. v2 reads `tx.gasprice` directly (operator no longer trusted to report it); `tokenPriceInWei` is operator-supplied but bounded by `MAX_GAS_REFUND_WEI` (0.1 ETH) — an `immutable` ceiling. Per-callsite `overhead` literals are tuned against the `gasRefund.spec.js` ratio benchmark to keep `refund / actual` within **[0.98, 1.15]**. Refunds are best-effort on user-facing edit paths and hard on settle paths.

### 7. Two trust models for one-time token payments
- `processTokenPayment` (**trustless**): one Permit2 witness signature binds merchant + exact amount + fee split + gas slice + uuid — for QBitFlow-SDK clients, any ERC20.
- `processX402PaymentExact` (**trusted-merchant**): vanilla EIP-3009 `TransferWithAuthorization` so **any x402 client** works with no QBitFlow SDK — but EIP-3009 only binds `to = contract` + `value`, so merchant/fees/gas are operator-asserted. Vanilla-SDK compatibility and merchant-trustlessness can't coexist on EIP-3009-to-contract. `rescueX402` recovers funds if the auth is front-run straight to the token.

### 8. Two-key admin with nonce replay protection
Owner rotation and cosigner rotation both require `onlyOwner` **and** a fresh cosigner EIP-712 signature (nonce-consumed). The cosigner is a cold key reserved for these rotations. All signed admin/user operations (`updateMaxAmountPerCycle`, `updateOwner`, `updateCosigner`, `rotate*Signer`) are protected by a per-signer nonce.

## 🔐 Security Features

### Access Control & Reentrancy
- `onlyOwner` on owner-gated functions; `nonReentrant` on payment/settlement paths.
- Owner/cosigner rotation is two-key (owner tx + cosigner signature) and nonce-protected.
- `forceCancelSubscription` is owner-only (disputes/chargebacks) and bypasses the overdue guard.

### Consent Integrity (EIP-712 digest)
- `EIP712("QBitFlow", "1")` domain. Typehashes: `createSubscription`, `cancelSubscription`, `updateMaxAmountPerCycle`, `updateOwner`, `updateCosigner`, `rotateSessionSigner`, `processPayment` (native), `BatchAttestation` (atomic settle), plus the `TokenPayment` Permit2 witness.
- The stored `digest` commits the subscription terms the user signed, including `maxAmountPerCycle`; any drift reverts (`InvalidSignature` / `InvalidSigner`). Platform and organization fee rates are per-bill operator inputs within the on-chain caps (see Key Design Decision 3).
- EIP-1271 supported via `SignatureChecker` (smart-contract wallets can subscribe).

### Replay & Nonce Discipline
- Per-signer nonce map for signed admin/user ops (`InvalidNonce`).
- PAYG batches: monotonic nonce range (`InvalidNonceRange`); replay impossible because `nextNonce` advances past every settled batch.
- x402 one-shot replay is enforced by the token's own EIP-3009 authorization-state map.

### Fee Safety
- **Caps:** platform ≤ `MAX_FEE_PLATFORM_BPS` (15%) with a 0.5% floor; organization ≤ 50% of the post-platform remainder; referrer ≤ 50% **of the platform fee** (doesn't dilute the merchant or org).
- **Distinctness:** platform owner / organization / referrer must be distinct (`DuplicateFeeRecipient`) — stops disguising one composite fee as separate legs to one wallet.
- **Deadline-gated referral** for subscriptions (ignored for one-time payments).
- **x402 gas-slice guard:** the operator-asserted `gasAmount` must not exceed actual gas × `MAX_GAS_CLAIM_FACTOR_BPS` (1.5×) — prevents inflating the gas slice to swallow the merchant payout (`GasClaimExceedsActual`).

### Allowance & Per-Cycle Caps
- Per-sub Permit2 allowance isolation (one proxy per uuid).
- `maxAmountPerCycle` bounds each period's spend (including the gas-refund leg).
- `updateMaxAmountPerCycle`: increases capped at **3×** current (phishing guard, `MaxIncreaseExceeded`); decreases floored at `currentCycleUsed` (`MaxBelowCurrentCycle`).
- Caller-supplied proxy validated against the CREATE2 prediction (`InvalidProxy`); gas-refund token amount checked against the Permit2 `uint160` ceiling (`Overflow`).

### Token Compatibility
- **Standard ERC-20 only.** Fee-on-transfer / rebasing tokens are **not supported** (the off-chain operator gates onboarding) — every leg assumes exact-amount transfers.

## 💰 Fee Structure

```solidity
// MIN_FEE_FOR_CONTRACT_BPS = 50 (0.5% floor)   MAX_FEE_PLATFORM_BPS = 1500 (15%)
// MAX_FEE_ORGANIZATION_BPS = 5000 (50%)        MAX_FEE_REFERRER_BPS = 5000 (50% of platform fee)
// FEE_DENOMINATOR = 10000

grossPlatformFee = amount * max(platformFeeBps, 50) / 10000
referralFeeAmount = grossPlatformFee * referrerBps / 10000        // a slice OF the platform fee
platformFeeAmount = grossPlatformFee - referralFeeAmount
orgFeeAmount      = (amount - grossPlatformFee) * orgFeeBps / 10000
merchantAmount    = amount - grossPlatformFee - orgFeeAmount
```
The four `Amounts` legs sum to the gross billed amount.

## 📊 Constants

```solidity
uint16  FEE_DENOMINATOR            = 10000;
uint32  MIN_FREQUENCY              = 1 hours;     // drain-rate floor (60s in tests)
uint16  MIN_FEE_FOR_CONTRACT_BPS   = 50;          // 0.5% platform floor
uint16  MAX_FEE_PLATFORM_BPS       = 1500;        // 15%
uint16  MAX_FEE_ORGANIZATION_BPS   = 5000;        // 50% of post-platform remainder
uint16  MAX_FEE_REFERRER_BPS       = 5000;        // 50% of the platform fee
uint256 MAX_GAS_REFUND_WEI         = 0.1 ether;   // immutable gas-refund ceiling
uint16  MAX_GAS_CLAIM_FACTOR_BPS   = 15000;       // x402 gas-slice guard (1.5×)
uint16  MAX_INCREASE_FACTOR_BPS    = 30000;       // 3× per-call cap raise
```

## 📡 Events

| Event | Emitted by |
|-------|------------|
| `PaymentProcessed(uuid, from, to, mint, amounts)` | `processPayment` / `processTokenPayment` (`mint = 0x0` for native) |
| `X402PaymentProcessed(uuid, from, to, mint, amounts, gasAmount, requestHash)` | `processX402PaymentExact` / `rescueX402` |
| `ProxyDeployed(uuid, proxy)` | first proxy deploy for a uuid |
| `SubscriptionCreated(uuid, subscriber, merchant, mint, nextPaymentDue, initialAllowance, frequency, organization, referral, referralFeeBps, referralDeadline, mode, sessionSigner)` | `createSubscription` |
| `SubscriptionPaymentProcessed(uuid, subscriber, mint, nextPaymentDue, amounts, remainingAllowance)` | `executeSubscription` |
| `X402BatchSettled(uuid, subscriber, mint, merkleRoot, firstNonce, lastNonce, nextPaymentDue, amounts, remainingAllowance)` | `settleX402Batch` / X402 atomic-settle |
| `MerchantX402BatchSettled(… same shape …)` | `settleMerchantX402Batch` / MerchantX402 atomic-settle |
| `SessionSignerRotated(uuid, oldSessionSigner, newSessionSigner, settledInSameTx)` | rotation |
| `SubscriptionCancelled(uuid)` / `SubscriptionForceCancelled(uuid)` / `SubscriptionStopped(uuid)` | cancel paths |
| `MaxAmountPerCycleUpdated(uuid, newMaxAmountPerCycle)` | `updateMaxAmountPerCycle` |
| `AllowanceExtended(uuid, newAmount, newExpiration)` | `extendAllowance` |
| `GasRefundProcessed(uuid, amount)` | every successful gas refund |
| `OwnerUpdated(newOwner)` / `CosignerUpdated(newCosigner)` | admin rotation |

## ⚠️ Errors

```
InvalidSignature  InvalidAddress  ZeroAmount  InvalidFeePercentage  TransferFailed(reason)
SubscriptionNotActive  SubscriptionAlreadyExists  PaymentNotDueYet  InvalidFrequency
InsufficientAllowance  AllowanceTooLow  MaxAmountPerCycleExceeded  InvalidSigner  InvalidNonce
Expired  CannotCancelOverdue  DuplicateFeeRecipient  ReferrerFeePercentageTooHigh
OrganizationFeePercentageTooHigh  InvalidReferrerDeadline  WrongSettleMode  InvalidNonceRange
PayloadExpired  UserAttestationInvalid  AmountMismatch  InvalidGasRefundParams
GasRefundExceedsCap  GasClaimExceedsActual  MaxIncreaseExceeded  MaxBelowCurrentCycle
NoChange  InvalidProxy  Overflow
```

## ⛽ Gas Refund Mechanism

The operator (backend) submits the transaction and pays ETH gas, then is reimbursed in the user's token within the same tx.

- **Gas measured on-chain:** `gasUsed = initialGas - gasleft() + overhead` (per-callsite `overhead` literal), priced at **`tx.gasprice`** — no operator-supplied gas price.
- **Hard ceiling:** `gasUsed * tx.gasprice > MAX_GAS_REFUND_WEI` (0.1 ETH) reverts with `GasRefundExceedsCap`.
- **Calibration:** the `gasRefund.spec.js` benchmark logs `refund / actual_eth_cost` per callsite; overhead literals are tuned to keep the ratio in **[0.98, 1.15]** (≤2% under-recovery, ≤15% overcharge). Re-tune when adding a new gas-refunding function — branch structure (warm vs. cold SLOADs) matters more than function purpose.
- **Best-effort vs. hard:** edit paths (`updateMaxAmountPerCycle`, `extendAllowance`) never lock the user out on refund failure; settle paths require the refund.

## 🌐 x402 Integration

For the vanilla x402 (EIP-3009) one-shot flow and the exact Permit2 witness wire-format the facilitator backend must produce. In short:

1. Client gets HTTP `402` with payment requirements (fee config + request hash).
2. Client signs the Permit2 `PermitWitnessTransferFrom` (or a standard EIP-3009 authorization for the vanilla path).
3. Client retries with the signature in a header.
4. Facilitator `/verify` validates the signature + parameters.
5. Facilitator `/settle` submits `processTokenPayment` (witness) or `processX402PaymentExact` (EIP-3009).

## 🔁 Cross-Chain Parity

QBitFlow ships parallel **EVM** (this repo) and **Solana** (`../sol`, Anchor) implementations kept at feature/security/flow parity. **The EVM contract is the reference; the Solana program follows.** Intentional, chain-specific differences (do not "fix" one toward the other):

| Concern | EVM (v2) | Solana |
|---------|----------|--------|
| Consent | EIP-712 signatures submitted by the operator | live tx signers (subscriber/payer signs the tx) |
| Allowance isolation | per-sub CREATE2 proxies + Permit2 | `PermitRegistry` per `(subscriber, mint)` + SPL delegate |
| Gas price | `tx.gasprice` | backend-supplied `ComputeRefundData` (no on-chain gas price) |
| `maxAmountPerCycle` in digest | **committed** (subscriber signs a param subset) | omitted (subscriber signs the whole tx) |
| One-time token paths | two: `processTokenPayment` (trustless) + `processX402PaymentExact` (trusted-merchant) | one: `process_token_payment` (payer is a live signer) |

## 📜 Deployment

```bash
npx hardhat node                       # local node
npm run deploy-test <co-signer-address>  # deploy to localhost
```
Outputs: `deployed-addresses.json`, `gas-usage.txt`, `test-accounts.txt`, and `abi/` (frontend integration).

## 🌐 Supported Networks

Any EVM-compatible chain with [Permit2](https://github.com/Uniswap/permit2) deployed at the canonical address: Ethereum (mainnet, Sepolia), Polygon, Arbitrum, Optimism, Base, Avalanche, BSC.

## 📄 License

Licensed under the Mozilla Public License 2.0 — see [LICENSE](LICENSE).

## 🔒 Security

For security concerns, email _security@qbitflow.app_. Do not open public issues for vulnerabilities.

## 📞 Support

- **Website:** [qbitflow.app](https://qbitflow.app)
- **Documentation:** [qbitflow.app/docs](https://qbitflow.app/docs)
- **Email:** support@qbitflow.app
