// v2 gas-refund ratio harness.
//
// For each function that uses the `gasRefund` modifier (or a manual `refundGas`
// call), this file:
//   1. Executes a representative call.
//   2. Computes the operator's actual ETH cost = `tx.gasUsed * tx.effectiveGasPrice`.
//   3. Computes the refund the operator received in token-equivalent gas units.
//   4. Logs ratio = `refund / expected_eth_equivalent`.
//   5. Asserts ratio in [0.98, 1.15].
//
// COVERAGE: each callsite is exercised in TWO fee configurations:
//   - PLATFORM-ONLY (no org/referrer extras): the cheapest path, fewest ERC20
//     transfers in the body. Ratio risk: refund OVER-estimates (over RATIO_MAX).
//   - WITH-EXTRAS (platform + org + referrer): the most expensive path, three
//     extra ERC20 transfers in the body. Ratio risk: refund UNDER-estimates
//     (under RATIO_MIN). The per-callsite overhead constants were originally
//     tuned with extras enabled; this file verifies both ends.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { TOKEN_DECIMALS, tokenPriceInWei } = require("./helpers/constants");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signUpdateMaxAmountPerCycle,
	signRotateSessionSigner,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;
const ZH = ethers.ZeroHash;

const EMPTY_SETTLE = {
	amount: 0,
	firstNonce: 0,
	lastNonce: 0,
	merkleRoot: ZH,
	attestation: "0x",
};

// Strict bounds. Operator must recover ≥98%; subscriber overpays ≤15%.
const RATIO_MIN = 0.98;
const RATIO_MAX = 1.15;

// FEE_CONFIGS: parameterizes every test case. PLATFORM_ONLY exercises the
// no-extras path (just `platformFeeBps`); WITH_EXTRAS adds org + referrer fees
// (3 extra ERC20 transfers in the settle path). Both should land in bounds.
function makeFeeConfigs({ orgAddr, referrerAddr, referrerDeadline }) {
	return {
		PLATFORM_ONLY: {
			label: "platform-only",
			createDigestOrg: orgAddr,
			createDigestRef: EMPTY_REFERRER,
			fees: buildFees({ platformFeeBps: 500, organization: orgAddr }),
		},
		WITH_EXTRAS: {
			label: "with org+ref",
			createDigestOrg: orgAddr,
			createDigestRef: { referrer: referrerAddr, feeBps: 3000, deadline: referrerDeadline },
			fees: {
				platformFeeBps: 500,
				organizationFee: { organization: orgAddr, feeBps: 250 },
				referrerFee: { referrer: referrerAddr, feeBps: 3000, deadline: referrerDeadline },
			},
		},
	};
}

describe("Gas refund — ratio harness (v2)", () => {
	let owner, user, merchant, org, referrerWallet, cosigner;
	let token, system;
	let provider;
	let FEE_CONFIGS;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, referrerWallet, cosigner] = await ethers.getSigners();
		provider = ethers.provider;

		token = await deployTokenPermit("PermitToken", "PRM", TOKEN_DECIMALS);
		system = await deploySystem(cosigner);

		await token.mint(user.address, ethers.parseUnits("100000", TOKEN_DECIMALS));
		await setupPermit2Approval(token, user);

		const now = (await provider.getBlock("latest")).timestamp;
		FEE_CONFIGS = makeFeeConfigs({
			orgAddr: org.address,
			referrerAddr: referrerWallet.address,
			referrerDeadline: now + 365 * 86400,
		});
	});

	const buildData = (uuid, amount, to = null) => ({
		uuid, from: user.address, to: to ?? merchant.address, tokenAddress: token.target, amount,
	});

	const makePermit2 = async (uuid, allowance, nonce = 0, forSubscription = true) => {
		const { timestamp } = await provider.getBlock("latest");
		const spender = forSubscription
			? await predictProxyForUuid(system, uuid)
			: await system.getAddress();
		return buildPermit2Data(user, {
			token: token.target,
			amount: allowance,
			expiration: timestamp + ONE_YEAR,
			nonce,
			spender,
			sigDeadline: timestamp + 3600,
		});
	};

	const expectedRefundInTokens = (rc) => {
		const cost = BigInt(rc.gasUsed) * BigInt(rc.gasPrice);
		return (cost * BigInt(tokenPriceInWei) + 10n ** 18n - 1n) / 10n ** 18n;
	};

	const logRatio = (label, rc, refund) => {
		const expected = expectedRefundInTokens(rc);
		const ratio = Number(refund) / Number(expected);
		console.log(`  ${label}: gasUsed=${rc.gasUsed}, refund=${refund}, expected=${expected}, ratio=${ratio.toFixed(3)}`);
		return ratio;
	};

	const buildRegularTerms = async (uuid, config, opts = {}) => {
		const allowance = opts.allowance ?? ethers.parseUnits("1000", TOKEN_DECIMALS);
		const permit2Data = await makePermit2(uuid, allowance);
		const data = buildData(uuid, opts.initialAmount ?? ethers.parseUnits("10", TOKEN_DECIMALS));
		const maxAmountPerCycle = opts.maxAmountPerCycle ?? ethers.parseUnits("500", TOKEN_DECIMALS);
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address, tokenAddress: token.target, frequency: SEVEN_DAYS, uuid,
			organization: config.createDigestOrg,
			referrer: config.createDigestRef.referrer,
			referrerBps: config.createDigestRef.feeBps,
			referrerDeadline: config.createDigestRef.deadline,
			sessionSigner: ZA, mode: SettleMode.Regular,
			maxAmountPerCycle,
		});
		return {
			data,
			maxAmountPerCycle,
			frequency: SEVEN_DAYS,
			mode: SettleMode.Regular,
			sessionSigner: ZA,
			permit2Data,
			fees: config.fees,
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
	};

	const buildPaygTerms = async (uuid, config, mode, sessionSigner, opts = {}) => {
		const allowance = opts.allowance ?? ethers.parseUnits("1000", TOKEN_DECIMALS);
		const permit2Data = await makePermit2(uuid, allowance);
		const maxAmountPerCycle = opts.maxAmountPerCycle ?? ethers.parseUnits("500", TOKEN_DECIMALS);
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address, tokenAddress: token.target, frequency: SEVEN_DAYS, uuid,
			organization: config.createDigestOrg,
			referrer: config.createDigestRef.referrer,
			referrerBps: config.createDigestRef.feeBps,
			referrerDeadline: config.createDigestRef.deadline,
			sessionSigner, mode,
			maxAmountPerCycle,
		});
		return {
			data: buildData(uuid, ethers.parseUnits("1", TOKEN_DECIMALS)),
			maxAmountPerCycle,
			frequency: SEVEN_DAYS,
			mode,
			sessionSigner,
			permit2Data,
			fees: config.fees,
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
	};

	// Generates a uuid unique to (callsite, fee-config) so they don't collide
	// across the two parametrized describe blocks.
	const tagUuid = (callsite, configLabel) => {
		const hex = ethers.keccak256(ethers.toUtf8Bytes(`${callsite}|${configLabel}`)).slice(2, 34);
		return "0x" + hex;
	};

	const runCases = (configKey) => {
		const cfg = () => FEE_CONFIGS[configKey];

		describe(`[${configKey}]`, () => {
			it("createSubscription (Regular) — ratio", async () => {
				const uuid = tagUuid("create-regular", configKey);
				const terms = await buildRegularTerms(uuid, cfg());

				const before = await token.balanceOf(owner.address);
				const tx = await system.createSubscription(terms, getTokenPrice());
				const rc = await tx.wait();
				// On the initial bill, owner receives platformFee*amount/10000 + gasRefund.
				const platformFee = (terms.data.amount * BigInt(cfg().fees.platformFeeBps)) / 10000n;
				const refCut = (platformFee * BigInt(cfg().fees.referrerFee.feeBps)) / 10000n;
				const netOwnerFee = platformFee - refCut;
				const refund = (await token.balanceOf(owner.address)) - before - netOwnerFee;
				const ratio = logRatio(`createSub Regular [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("executeSubscription — ratio", async () => {
				const uuid = tagUuid("execute", configKey);
				const terms = await buildRegularTerms(uuid, cfg());
				await system.createSubscription(terms, getTokenPrice());
				await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
				await provider.send("evm_mine", []);

				const amount = ethers.parseUnits("50", TOKEN_DECIMALS);
				const platformFee = (amount * BigInt(cfg().fees.platformFeeBps)) / 10000n;
				const refCut = (platformFee * BigInt(cfg().fees.referrerFee.feeBps)) / 10000n;
				const netOwnerFee = platformFee - refCut;

				const before = await token.balanceOf(owner.address);
				const tx = await system.executeSubscription(
					buildData(uuid, amount), SEVEN_DAYS, cfg().fees, getTokenPrice(),
				);
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before - netOwnerFee;
				const ratio = logRatio(`executeSub [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("createSubscription (X402) — ratio", async () => {
				const uuid = tagUuid("create-x402", configKey);
				const terms = await buildPaygTerms(uuid, cfg(), SettleMode.X402, user.address);

				const before = await token.balanceOf(owner.address);
				const tx = await system.createSubscription(terms, getTokenPrice());
				const rc = await tx.wait();
				// PAYG modes don't bill on create — refund is the entire delta.
				const refund = (await token.balanceOf(owner.address)) - before;
				const ratio = logRatio(`createSub X402 [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("settleX402Batch — ratio", async () => {
				const uuid = tagUuid("settle-x402", configKey);
				const terms = await buildPaygTerms(uuid, cfg(), SettleMode.X402, user.address);
				await system.createSubscription(terms, getTokenPrice());
				await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
				await provider.send("evm_mine", []);

				const amount = ethers.parseUnits("50", TOKEN_DECIMALS);
				const platformFee = (amount * BigInt(cfg().fees.platformFeeBps)) / 10000n;
				const refCut = (platformFee * BigInt(cfg().fees.referrerFee.feeBps)) / 10000n;
				const netOwnerFee = platformFee - refCut;

				const before = await token.balanceOf(owner.address);
				const tx = await system.settleX402Batch(
					buildData(uuid, amount), SEVEN_DAYS, cfg().fees,
					user.address, 0, 0, ZH, getTokenPrice(),
				);
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before - netOwnerFee;
				const ratio = logRatio(`settleX402Batch [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("settleMerchantX402Batch — ratio", async () => {
				const uuid = tagUuid("settle-mx402", configKey);
				// MerchantX402: the sessionSigner is the merchant's key.
				const terms = await buildPaygTerms(uuid, cfg(), SettleMode.MerchantX402, merchant.address);
				await system.createSubscription(terms, getTokenPrice());
				await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
				await provider.send("evm_mine", []);

				const amount = ethers.parseUnits("50", TOKEN_DECIMALS);
				const platformFee = (amount * BigInt(cfg().fees.platformFeeBps)) / 10000n;
				const refCut = (platformFee * BigInt(cfg().fees.referrerFee.feeBps)) / 10000n;
				const netOwnerFee = platformFee - refCut;

				const before = await token.balanceOf(owner.address);
				const tx = await system.settleMerchantX402Batch(
					buildData(uuid, amount),
					SEVEN_DAYS, cfg().fees,
					merchant.address, 0, 0, ZH, getTokenPrice(),
				);
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before - netOwnerFee;
				const ratio = logRatio(`settleMerchantX402Batch [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("updateMaxAmountPerCycle — ratio", async () => {
				const uuid = tagUuid("update-max", configKey);
				const terms = await buildRegularTerms(uuid, cfg(), {
					initialAmount: ethers.parseUnits("10", TOKEN_DECIMALS),
					maxAmountPerCycle: ethers.parseUnits("100", TOKEN_DECIMALS),
				});
				await system.createSubscription(terms, getTokenPrice());

				const newMax = ethers.parseUnits("250", TOKEN_DECIMALS);
				const nonce = await system.nonceOf(user.address);
				const sig = await signUpdateMaxAmountPerCycle(system, user, { uuid, newMaxAmountPerCycle: newMax, nonce });

				const before = await token.balanceOf(owner.address);
				const tx = await system.updateMaxAmountPerCycle(
					terms.data, terms.frequency,
					terms.fees.organizationFee, terms.fees.referrerFee, terms.sessionSigner,
					newMax, nonce, { v: sig.v, r: sig.r, s: sig.s }, getTokenPrice(),
				);
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before;
				const ratio = logRatio(`updateMaxAmountPerCycle [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("extendAllowance — ratio", async () => {
				const uuid = tagUuid("extend", configKey);
				const terms = await buildRegularTerms(uuid, cfg());
				await system.createSubscription(terms, getTokenPrice());

				const newPermit2Data = await makePermit2(uuid, ethers.parseUnits("2000", TOKEN_DECIMALS), 1);

				const before = await token.balanceOf(owner.address);
				const tx = await system.extendAllowance(uuid, newPermit2Data, getTokenPrice());
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before;
				const ratio = logRatio(`extendAllowance [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			it("rotateSessionSigner (plain) — ratio", async () => {
				const uuid = tagUuid("rotate", configKey);
				const sessionK1 = ethers.Wallet.createRandom();
				const sessionK2 = ethers.Wallet.createRandom();

				const terms = await buildPaygTerms(uuid, cfg(), SettleMode.X402, sessionK1.address);
				await system.createSubscription(terms, getTokenPrice());

				const nonce = await system.nonceOf(user.address);
				const rotSig = await signRotateSessionSigner(system, user, { uuid, newSessionSigner: sessionK2.address, nonce });

				const before = await token.balanceOf(owner.address);
				const tx = await system.rotateSessionSigner(
					uuid,
					{ uuid, from: user.address, to: merchant.address, tokenAddress: token.target, amount: 0n },
					SEVEN_DAYS,
					cfg().fees,
					sessionK1.address, sessionK2.address,
					nonce,
					{ v: rotSig.v, r: rotSig.r, s: rotSig.s },
					EMPTY_SETTLE,
					false,
					getTokenPrice(),
				);
				const rc = await tx.wait();
				const refund = (await token.balanceOf(owner.address)) - before;
				const ratio = logRatio(`rotateSessionSigner plain [${cfg().label}]`, rc, refund);
				expect(ratio).to.be.gt(RATIO_MIN).and.lt(RATIO_MAX);
			});

			// Neither processX402PaymentExact NOR processTokenPayment is part of the refund-ratio
			// harness anymore: both one-time token paths have the operator PASS `gasAmount` (a slice
			// of the user-signed value) rather than computing a modifier refund. The contract only
			// guards gasAmount <= actualGas * factor. Guard behavior is covered in x402-exact.spec.js
			// and payment.permit.spec.js.
		});
	};

	runCases("PLATFORM_ONLY");
	runCases("WITH_EXTRAS");
});
