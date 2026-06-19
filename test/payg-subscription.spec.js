// PAYG create + cancel flow. Settlement covered separately by `x402.spec.js`
// and `merchant-x402.spec.js`. v2: unified `createSubscription` for all modes.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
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

describe("PAYG subscription: create + cancel", () => {
	let owner, user, merchant, org, sessionKey, cosigner;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, sessionKey, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenPermit("PermitToken", "PRM", 18);
		system = await deploySystem(cosigner);
		await token.mint(user.address, ethers.parseEther("10000"));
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

	const buildPaygSubTerms = async ({
		uuid,
		mode,
		sessionSigner,
		frequency = SEVEN_DAYS,
		maxAmountPerCycle = ethers.parseEther("1000"),
		initialAmount = ethers.parseEther("50"),
		allowance = ethers.parseEther("1000"),
		signer = user,
	}) => {
		const permit2Data = await makePermit2(uuid, allowance);
		const data = buildData(uuid, initialAmount);
		const userSig = await signCreateSubscription(system, signer, {
			to: merchant.address,
			tokenAddress: token.target,
			frequency,
			uuid,
			organization: org.address,
			sessionSigner,
			mode,
			maxAmountPerCycle,
		});

		return {
			data,
			maxAmountPerCycle,
			frequency,
			mode,
			sessionSigner,
			permit2Data,
			fees: buildFees({ organization: org.address }),
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
	};

	it("creates an X402 PAYG subscription with sessionSigner bound in digest", async () => {
		const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.X402, sessionSigner: sessionKey.address,
		});

		await expect(system.createSubscription(terms, getTokenPrice())).to.emit(system, "SubscriptionCreated");

		const state = await system.getSubscription(uuid);
		expect(state.mode).to.eq(SettleMode.X402);
		expect(state.nextNonce).to.eq(0);
		expect(state.active).to.be.true;
		expect(state.stopped).to.be.false;
	});

	it("creates a MerchantX402 PAYG subscription (sessionSigner = merchant key)", async () => {
		const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.MerchantX402, sessionSigner: ZA,
		});

		await system.createSubscription(terms, getTokenPrice());

		const state = await system.getSubscription(uuid);
		expect(state.mode).to.eq(SettleMode.MerchantX402);
		expect(state.active).to.be.true;
	});

	it("Regular mode + non-zero sessionSigner is rejected (InvalidAddress)", async () => {
		const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.Regular, sessionSigner: sessionKey.address,
		});

		await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "InvalidAddress");
	});

	it("cancelPayAsYouGoSubscription marks as stopped (X402)", async () => {
		const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.X402, sessionSigner: sessionKey.address,
		});
		await system.createSubscription(terms, getTokenPrice());

		const cancelSig = await signCancelSubscription(system, user, uuid);
		await expect(system.cancelPayAsYouGoSubscription(uuid, cancelSig))
			.to.emit(system, "SubscriptionStopped");

		const state = await system.getSubscription(uuid);
		expect(state.active).to.be.true;
		expect(state.stopped).to.be.true;
	});

	it("second cancel call after stopped is a no-op", async () => {
		const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.X402, sessionSigner: sessionKey.address,
		});
		await system.createSubscription(terms, getTokenPrice());

		const cancelSig = await signCancelSubscription(system, user, uuid);
		await system.cancelPayAsYouGoSubscription(uuid, cancelSig);
		await expect(system.cancelPayAsYouGoSubscription(uuid, cancelSig)).to.not.be.reverted;
	});

	// M1 mode guards (parity with Solana): a PAYG sub can only be cancelled via the PAYG path
	// (otherwise a subscriber could delete it before nextPaymentDue and escape the final-period
	// accrued bill), and a Regular sub can only be cancelled via cancelSubscription.
	it("cancelSubscription rejects a PAYG sub (WrongSettleMode)", async () => {
		const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.X402, sessionSigner: sessionKey.address,
		});
		await system.createSubscription(terms, getTokenPrice());

		const cancelSig = await signCancelSubscription(system, user, uuid);
		await expect(system.cancelSubscription(uuid, cancelSig))
			.to.be.revertedWithCustomError(system, "WrongSettleMode");
	});

	it("cancelPayAsYouGoSubscription rejects a Regular sub (WrongSettleMode)", async () => {
		const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
		const terms = await buildPaygSubTerms({
			uuid, mode: SettleMode.Regular, sessionSigner: ethers.ZeroAddress,
		});
		await system.createSubscription(terms, getTokenPrice());

		const cancelSig = await signCancelSubscription(system, user, uuid);
		await expect(system.cancelPayAsYouGoSubscription(uuid, cancelSig))
			.to.be.revertedWithCustomError(system, "WrongSettleMode");
	});
});
