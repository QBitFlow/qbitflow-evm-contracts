const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signCancelSubscription,
	signUpdateMaxAmountPerCycle,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const ZA = ethers.ZeroAddress;
const SEVEN_DAYS = 7 * 86400;
const HALF_HOUR = 1800;
const ONE_YEAR = 365 * 86400;

describe("QBitFlowPaymentSystem - Subscription (Permit2, Regular mode)", () => {
	let owner, user, merchant, org, cosigner;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, cosigner] = await ethers.getSigners();
		provider = ethers.provider;

		token = await deployTokenPermit("PermitToken", "PRM", 18);
		system = await deploySystem(cosigner);

		await token.mint(user.address, ethers.parseEther("10000"));
		await setupPermit2Approval(token, user);
	});

	const buildData = (uuid, amount) => ({
		uuid,
		from: user.address,
		to: merchant.address,
		tokenAddress: token.target,
		amount,
	});

	const makePermit2 = async (uuid, allowance, sigDeadlineOffset = 3600, signer = user, expirationOffset = ONE_YEAR) => {
		const proxy = await predictProxyForUuid(system, uuid);
		const { timestamp } = await provider.getBlock("latest");
		return buildPermit2Data(signer, {
			token: token.target,
			amount: allowance,
			expiration: timestamp + expirationOffset,
			nonce: 0,
			spender: proxy,
			sigDeadline: timestamp + sigDeadlineOffset,
		});
	};

	const buildRegularSubTerms = async ({
		uuid,
		frequency = SEVEN_DAYS,
		maxAmountPerCycle = ethers.parseEther("1000"),
		initialAmount = ethers.parseEther("50"),
		allowance = ethers.parseEther("1000"),
		organization = null,
		referrer = EMPTY_REFERRER,
		platformFeeBps = 0,
		organizationFeeBps = 0,
		signer = user,
	}) => {
		const permit2Data = await makePermit2(uuid, allowance, 3600, signer);
		const data = buildData(uuid, initialAmount);
		const orgAddr = organization === null ? org.address : organization;
		const userSig = await signCreateSubscription(system, signer, {
			to: merchant.address,
			tokenAddress: token.target,
			frequency,
			uuid,
			organization: orgAddr,
			referrer: referrer.referrer,
			referrerBps: referrer.feeBps,
			referrerDeadline: referrer.deadline,
			sessionSigner: ZA,
			mode: SettleMode.Regular,
			maxAmountPerCycle,
		});

		const fees = {
			platformFeeBps,
			organizationFee: { organization: orgAddr, feeBps: organizationFeeBps },
			referrerFee: referrer,
		};

		return {
			data,
			maxAmountPerCycle,
			frequency,
			mode: SettleMode.Regular,
			sessionSigner: ZA,
			permit2Data,
			fees,
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
	};

	async function setupSubscription(opts) {
		const terms = await buildRegularSubTerms(opts);
		const tx = await system.createSubscription(terms, getTokenPrice());
		await tx.wait();
		return terms;
	}

	describe("createSubscription", () => {
		it("creates with valid Permit2 + EIP-712 sig and emits SubscriptionCreated", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			const terms = await buildRegularSubTerms({ uuid });

			await expect(system.createSubscription(terms, getTokenPrice())).to.emit(system, "SubscriptionCreated");

			const sub = await system.getSubscription(uuid);
			expect(sub.signer).to.eq(user.address);
			expect(sub.active).to.be.true;
			expect(sub.maxAmountPerCycle).to.eq(ethers.parseEther("1000"));
			expect(sub.digest).to.not.eq(ethers.ZeroHash);
		});

		it("reverts on invalid user signature", async () => {
			const uuid = uuidToBytes16("BADBAD00-1111-2222-3333-444444444444");
			const terms = await buildRegularSubTerms({ uuid, signer: merchant }); // wrong signer

			await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("reverts when frequency < MIN_FREQUENCY (1 hour)", async () => {
			const uuid = uuidToBytes16("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE");
			const terms = await buildRegularSubTerms({ uuid, frequency: HALF_HOUR });

			await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "InvalidFrequency");
		});

		it("reverts when maxAmountPerCycle <= initialAmount (no headroom)", async () => {
			const uuid = uuidToBytes16("CCCCCCCC-1111-2222-3333-444444444444");
			const terms = await buildRegularSubTerms({
				uuid,
				maxAmountPerCycle: ethers.parseEther("100"),
				initialAmount: ethers.parseEther("100"),
				allowance: ethers.parseEther("100"),
			});

			await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "MaxAmountPerCycleExceeded");
		});

		it("reverts on duplicate uuid", async () => {
			const uuid = uuidToBytes16("DDDDDDDD-1111-2222-3333-444444444444");
			await setupSubscription({ uuid });

			const proxy = await predictProxyForUuid(system, uuid);
			const { timestamp } = await provider.getBlock("latest");
			const permit2Data = await buildPermit2Data(user, {
				token: token.target,
				amount: ethers.parseEther("1000"),
				expiration: timestamp + ONE_YEAR,
				nonce: 1,
				spender: proxy,
				sigDeadline: timestamp + 3600,
			});
			const userSig = await signCreateSubscription(system, user, {
				to: merchant.address,
				tokenAddress: token.target,
				frequency: SEVEN_DAYS,
				uuid,
				organization: org.address,
				sessionSigner: ZA,
				mode: SettleMode.Regular,
				maxAmountPerCycle: ethers.parseEther("1000"),
			});
			const terms = {
				data: buildData(uuid, ethers.parseEther("50")),
				maxAmountPerCycle: ethers.parseEther("1000"),
				frequency: SEVEN_DAYS,
				mode: SettleMode.Regular,
				sessionSigner: ZA,
				permit2Data,
				fees: buildFees({ organization: org.address }),
				userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
			};

			await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "SubscriptionAlreadyExists");
		});

		it("reverts when called by non-owner", async () => {
			const uuid = uuidToBytes16("EEEEEEEE-1111-2222-3333-444444444444");
			const terms = await buildRegularSubTerms({ uuid });

			await expect(
				system.connect(merchant).createSubscription(terms, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "InvalidSigner");
		});
	});

	describe("executeSubscription", () => {
		let uuid;
		beforeEach(async () => {
			uuid = uuidToBytes16("22222222-3333-4444-5555-666666666666");
			await setupSubscription({ uuid, allowance: ethers.parseEther("2000") });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);
		});

		it("processes payment, splits fees, advances nextPaymentDue by exactly `frequency`", async () => {
			const amount = ethers.parseEther("100");
			const fees = buildFees({
				platformFeeBps: 200,
				organization: org.address,
				organizationFeeBps: 100,
			});
			const data = buildData(uuid, amount);

			const subBefore = await system.getSubscription(uuid);
			const previousDue = subBefore.nextPaymentDue;

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOrg = await token.balanceOf(org.address);

			await expect(
				system.executeSubscription(data, SEVEN_DAYS, fees, getTokenPrice()),
			).to.emit(system, "SubscriptionPaymentProcessed");

			const ownerCut = (amount * 200n) / 10000n;
			const orgCut = ((amount - ownerCut) * 100n) / 10000n;
			const merchantCut = amount - ownerCut - orgCut;
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + merchantCut);
			expect(await token.balanceOf(org.address)).to.eq(beforeOrg + orgCut);

			const subAfter = await system.getSubscription(uuid);
			expect(subAfter.nextPaymentDue).to.eq(previousDue + BigInt(SEVEN_DAYS));
		});

		it("reverts before nextPaymentDue", async () => {
			const fees = buildFees({ platformFeeBps: 100, organization: org.address });
			await system.executeSubscription(buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, fees, getTokenPrice());

			await expect(
				system.executeSubscription(buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, fees, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "PaymentNotDueYet");
		});

		it("digest mismatch: passing a different organization is rejected (param tampering)", async () => {
			const fees = buildFees({ platformFeeBps: 100, organization: merchant.address }); // wrong org
			await expect(
				system.executeSubscription(buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, fees, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("digest mismatch: tampered frequency is rejected", async () => {
			const fees = buildFees({ platformFeeBps: 100, organization: org.address });
			await expect(
				system.executeSubscription(buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS + 1, fees, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("reverts on amount >= maxAmountPerCycle (no headroom for gas refund)", async () => {
			const amount = ethers.parseEther("1000"); // == maxAmountPerCycle
			const fees = buildFees({ platformFeeBps: 100, organization: org.address });
			await expect(
				system.executeSubscription(buildData(uuid, amount), SEVEN_DAYS, fees, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "MaxAmountPerCycleExceeded");
		});

		it("reverts on zero amount", async () => {
			const fees = buildFees({ platformFeeBps: 100, organization: org.address });
			await expect(
				system.executeSubscription(buildData(uuid, 0n), SEVEN_DAYS, fees, getTokenPrice()),
			).to.be.revertedWithCustomError(system, "ZeroAmount");
		});
	});

	describe("cancelSubscription", () => {
		let uuid;
		beforeEach(async () => {
			uuid = uuidToBytes16("33333333-1111-2222-3333-444444444444");
			await setupSubscription({ uuid, initialAmount: ethers.parseEther("1"), allowance: ethers.parseEther("1000") });
		});

		it("user can cancel with valid signature (not overdue)", async () => {
			const sig = await signCancelSubscription(system, user, uuid);
			await expect(system.cancelSubscription(uuid, sig)).to.emit(system, "SubscriptionCancelled").withArgs(uuid);

			const sub = await system.getSubscription(uuid);
			expect(sub.active).to.be.false;
		});

		it("CannotCancelOverdue when next payment is in the past", async () => {
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);
			const sig = await signCancelSubscription(system, user, uuid);
			await expect(system.cancelSubscription(uuid, sig)).to.be.revertedWithCustomError(system, "CannotCancelOverdue");
		});

		it("invalid signature is rejected", async () => {
			const badSig = await signCancelSubscription(system, merchant, uuid); // wrong signer
			await expect(system.cancelSubscription(uuid, badSig)).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("no-op on already-inactive subscription (no revert)", async () => {
			const sig = await signCancelSubscription(system, user, uuid);
			await system.cancelSubscription(uuid, sig);
			await expect(system.cancelSubscription(uuid, sig)).to.not.be.reverted;
		});
	});

	describe("forceCancelSubscription", () => {
		it("emits SubscriptionForceCancelled (not SubscriptionCancelled)", async () => {
			const uuid = uuidToBytes16("44444444-1111-2222-3333-444444444444");
			await setupSubscription({ uuid });

			await expect(system.forceCancelSubscription(uuid))
				.to.emit(system, "SubscriptionForceCancelled").withArgs(uuid)
				.and.to.not.emit(system, "SubscriptionCancelled");
		});

		it("rejects non-owner", async () => {
			const uuid = uuidToBytes16("55555555-1111-2222-3333-444444444444");
			await setupSubscription({ uuid });
			await expect(
				system.connect(user).forceCancelSubscription(uuid),
			).to.be.revertedWithCustomError(system, "InvalidSigner");
		});
	});

	describe("updateMaxAmountPerCycle", () => {
		let uuid;
		let activeTerms;
		beforeEach(async () => {
			uuid = uuidToBytes16("66666666-1111-2222-3333-444444444444");
			activeTerms = await setupSubscription({
				uuid,
				initialAmount: ethers.parseEther("100"),
				maxAmountPerCycle: ethers.parseEther("500"),
				allowance: ethers.parseEther("2000"),
			});
		});

		const callUpdate = async (newMaxAmountPerCycle, nonceOverride = null, signerOverride = null) => {
			const sigSigner = signerOverride ?? user;
			const nonce = nonceOverride ?? await system.nonceOf(user.address);
			const sig = await signUpdateMaxAmountPerCycle(system, sigSigner, { uuid, newMaxAmountPerCycle, nonce });
			return system.updateMaxAmountPerCycle(
				activeTerms.data,
				activeTerms.frequency,
				activeTerms.fees.organizationFee,
				activeTerms.fees.referrerFee,
				activeTerms.sessionSigner,
				newMaxAmountPerCycle,
				nonce,
				{ v: sig.v, r: sig.r, s: sig.s },
				getTokenPrice(),
			);
		};

		it("increases within 3× cap, emits MaxAmountPerCycleUpdated, then rejects replay", async () => {
			const newMax = ethers.parseEther("1200");
			const nonce = await system.nonceOf(user.address);
			const sig = await signUpdateMaxAmountPerCycle(system, user, { uuid, newMaxAmountPerCycle: newMax, nonce });

			await expect(
				system.updateMaxAmountPerCycle(
					activeTerms.data,
					activeTerms.frequency,
					activeTerms.fees.organizationFee,
					activeTerms.fees.referrerFee,
					activeTerms.sessionSigner,
					newMax,
					nonce,
					{ v: sig.v, r: sig.r, s: sig.s },
					getTokenPrice(),
				),
			).to.emit(system, "MaxAmountPerCycleUpdated").withArgs(uuid, newMax);

			expect((await system.getSubscription(uuid)).maxAmountPerCycle).to.eq(newMax);

			await expect(
				system.updateMaxAmountPerCycle(
					activeTerms.data,
					activeTerms.frequency,
					activeTerms.fees.organizationFee,
					activeTerms.fees.referrerFee,
					activeTerms.sessionSigner,
					newMax,
					nonce,
					{ v: sig.v, r: sig.r, s: sig.s },
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidNonce");
		});

		it("rejects increase beyond 3× cap (MaxIncreaseExceeded)", async () => {
			await expect(callUpdate(ethers.parseEther("1600"))).to.be.revertedWithCustomError(system, "MaxIncreaseExceeded");
		});

		it("allows decrease floored at currentCycleUsed", async () => {
			await expect(callUpdate(ethers.parseEther("200"))).to.emit(system, "MaxAmountPerCycleUpdated");
			expect((await system.getSubscription(uuid)).maxAmountPerCycle).to.eq(ethers.parseEther("200"));
		});

		it("rejects decrease below currentCycleUsed (MaxBelowCurrentCycle)", async () => {
			await expect(callUpdate(ethers.parseEther("50"))).to.be.revertedWithCustomError(system, "MaxBelowCurrentCycle");
		});

		it("rejects no-change (NoChange)", async () => {
			await expect(callUpdate(ethers.parseEther("500"))).to.be.revertedWithCustomError(system, "NoChange");
		});

		it("rejects when `data.from` != subscription.signer", async () => {
			const newMax = ethers.parseEther("1200");
			const nonce = await system.nonceOf(user.address);
			const sig = await signUpdateMaxAmountPerCycle(system, user, { uuid, newMaxAmountPerCycle: newMax, nonce });

			const wrongData = { ...activeTerms.data, from: merchant.address };
			await expect(
				system.updateMaxAmountPerCycle(
					wrongData,
					activeTerms.frequency,
					activeTerms.fees.organizationFee,
					activeTerms.fees.referrerFee,
					activeTerms.sessionSigner,
					newMax,
					nonce,
					{ v: sig.v, r: sig.r, s: sig.s },
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidSigner");
		});

		it("post-update: future settle uses the new cap (digest is re-bound)", async () => {
			await callUpdate(ethers.parseEther("1200"));
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			const fees = {
				platformFeeBps: 100,
				organizationFee: activeTerms.fees.organizationFee,
				referrerFee: activeTerms.fees.referrerFee,
			};
			await expect(
				system.executeSubscription(
					buildData(uuid, ethers.parseEther("800")),
					activeTerms.frequency,
					fees,
					getTokenPrice(),
				),
			).to.emit(system, "SubscriptionPaymentProcessed");
		});
	});

	describe("EIP-712 typehash regression — maxAmountPerCycle MUST be in the digest", () => {
		it("rejects when operator tampers maxAmountPerCycle post-signature", async () => {
			const uuid = uuidToBytes16("77777777-aaaa-bbbb-cccc-dddddddddddd");
			const proxy = await predictProxyForUuid(system, uuid);
			const { timestamp } = await provider.getBlock("latest");

			const userSignedMax = ethers.parseEther("100");
			const userSig = await signCreateSubscription(system, user, {
				to: merchant.address,
				tokenAddress: token.target,
				frequency: SEVEN_DAYS,
				uuid,
				organization: org.address,
				sessionSigner: ZA,
				mode: SettleMode.Regular,
				maxAmountPerCycle: userSignedMax,
			});

			const permit2Data = await buildPermit2Data(user, {
				token: token.target,
				amount: ethers.parseEther("10000"),
				expiration: timestamp + ONE_YEAR,
				nonce: 0,
				spender: proxy,
				sigDeadline: timestamp + 3600,
			});

			const tamperedMax = ethers.parseEther("10000");
			const terms = {
				data: buildData(uuid, ethers.parseEther("50")),
				maxAmountPerCycle: tamperedMax,
				frequency: SEVEN_DAYS,
				mode: SettleMode.Regular,
				sessionSigner: ZA,
				permit2Data,
				fees: buildFees({ organization: org.address }),
				userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
			};

			await expect(system.createSubscription(terms, getTokenPrice())).to.be.revertedWithCustomError(system, "InvalidSignature");
		});
	});

	describe("Per-sub allowance isolation (v2 invariant)", () => {
		it("two subs same (user, token): isolated proxies, draining one doesn't affect the other", async () => {
			const uuid1 = uuidToBytes16("aaaaaaaa-1111-2222-3333-444444444444");
			const uuid2 = uuidToBytes16("aaaaaaaa-5555-6666-7777-888888888888");

			await setupSubscription({
				uuid: uuid1,
				initialAmount: ethers.parseEther("10"),
				allowance: ethers.parseEther("200"),
				maxAmountPerCycle: ethers.parseEther("180"),
			});
			await setupSubscription({
				uuid: uuid2,
				initialAmount: ethers.parseEther("10"),
				allowance: ethers.parseEther("300"),
				maxAmountPerCycle: ethers.parseEther("250"),
			});

			const proxy1 = await predictProxyForUuid(system, uuid1);
			const proxy2 = await predictProxyForUuid(system, uuid2);
			expect(proxy1).to.not.eq(proxy2);

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);
			const fees = buildFees({ platformFeeBps: 100, organization: org.address });
			await system.executeSubscription(buildData(uuid1, ethers.parseEther("150")), SEVEN_DAYS, fees, getTokenPrice());

			const permit2 = await ethers.getContractAt("MockPermit2", "0x000000000022D473030F116dDEE9F6B43aC78BA3");
			const [amt1] = await permit2.allowance(user.address, token.target, proxy1);
			const [amt2] = await permit2.allowance(user.address, token.target, proxy2);

			expect(amt1).to.be.lt(ethers.parseEther("200"));
			expect(amt2).to.be.gt(ethers.parseEther("280"));
		});
	});
});
