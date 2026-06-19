// v2: subscriptions via Permit2 with a NON-permit token (WETH-like).
// The user does a one-time `approve(Permit2, max)` (gas-paying setup), then all
// subsequent flows are gasless via Permit2 PermitSingle signing — same UX as
// permit-supporting tokens. This file covers the "non-permit token" path; the
// permit-supporting equivalent lives in subscription.permit.spec.js.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenNoPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signCancelSubscription,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;

describe("Subscription via Permit2 with a non-permit token (no ERC2612)", () => {
	let owner, user, merchant, org, cosigner;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenNoPermit("NoPermit", "NOP", 18);
		system = await deploySystem(cosigner);

		await token.mint(user.address, ethers.parseEther("10000"));
		// One-time setup: user grants Permit2 unlimited ERC20 allowance. For
		// non-permit tokens this is the ETH-paying setup (vs. ERC2612 permit
		// to Permit2 for permit-supporting tokens).
		await setupPermit2Approval(token, user);
	});

	const buildData = (uuid, amount) => ({
		uuid, from: user.address, to: merchant.address, tokenAddress: token.target, amount,
	});

	const makePermit2 = async (uuid, allowance) => {
		const proxy = await predictProxyForUuid(system, uuid);
		const { timestamp } = await provider.getBlock("latest");
		return buildPermit2Data(user, {
			token: token.target,
			amount: allowance,
			expiration: timestamp + ONE_YEAR,
			nonce: 0,
			spender: proxy,
			sigDeadline: timestamp + 3600,
		});
	};

	const buildRegularSubTerms = async ({
		uuid,
		frequency = SEVEN_DAYS,
		maxAmountPerCycle = ethers.parseEther("1000"),
		initialAmount = ethers.parseEther("50"),
		allowance = ethers.parseEther("1000"),
	}) => {
		const permit2Data = await makePermit2(uuid, allowance);
		const data = buildData(uuid, initialAmount);
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address,
			tokenAddress: token.target,
			frequency,
			uuid,
			organization: org.address,
			sessionSigner: ZA,
			mode: SettleMode.Regular,
			maxAmountPerCycle,
		});

		return {
			data,
			maxAmountPerCycle,
			frequency,
			mode: SettleMode.Regular,
			sessionSigner: ZA,
			permit2Data,
			fees: buildFees({ organization: org.address }),
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
	};

	it("creates subscription with non-permit token via Permit2", async () => {
		const uuid = uuidToBytes16("11111111-2222-3333-4444-555555555555");
		const terms = await buildRegularSubTerms({ uuid });
		await system.createSubscription(terms, getTokenPrice());

		const sub = await system.getSubscription(uuid);
		expect(sub.signer).to.eq(user.address);
		expect(sub.active).to.be.true;
	});

	it("executeSubscription works through Permit2 + per-sub proxy", async () => {
		const uuid = uuidToBytes16("33333333-2222-3333-4444-555555555555");
		const terms = await buildRegularSubTerms({ uuid, allowance: ethers.parseEther("1000") });
		await system.createSubscription(terms, getTokenPrice());

		await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
		await provider.send("evm_mine", []);

		const before = await token.balanceOf(merchant.address);
		await system.executeSubscription(
			buildData(uuid, ethers.parseEther("50")),
			SEVEN_DAYS,
			buildFees({ platformFeeBps: 100, organization: org.address }),
			getTokenPrice(),
		);

		expect(await token.balanceOf(merchant.address)).to.eq(before + ethers.parseEther("49.5"));
	});

	it("subscription advances nextPaymentDue by exactly frequency", async () => {
		const uuid = uuidToBytes16("44444444-2222-3333-4444-555555555555");
		const terms = await buildRegularSubTerms({ uuid, initialAmount: ethers.parseEther("1") });
		await system.createSubscription(terms, getTokenPrice());

		await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
		await provider.send("evm_mine", []);

		const before = (await system.getSubscription(uuid)).nextPaymentDue;
		await system.executeSubscription(
			buildData(uuid, ethers.parseEther("10")),
			SEVEN_DAYS,
			buildFees({ platformFeeBps: 100, organization: org.address }),
			getTokenPrice(),
		);
		const after = (await system.getSubscription(uuid)).nextPaymentDue;
		expect(after).to.eq(before + BigInt(SEVEN_DAYS));
	});

	it("cancel works in non-permit mode", async () => {
		const uuid = uuidToBytes16("55555555-2222-3333-4444-555555555555");
		const terms = await buildRegularSubTerms({ uuid, initialAmount: ethers.parseEther("1") });
		await system.createSubscription(terms, getTokenPrice());

		const sig = await signCancelSubscription(system, user, uuid);
		await expect(system.cancelSubscription(uuid, sig)).to.emit(system, "SubscriptionCancelled");
	});
});
