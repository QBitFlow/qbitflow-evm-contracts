const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signProcessPayment,
	buildPermit2Data,
	buildPermit2WitnessData,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;
const GP = ethers.parseUnits("10", "gwei");
const txGp = { gasPrice: GP };

describe("Referrer fees", () => {
	let owner, user, merchant, org, referrer, attacker, cosigner;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, referrer, attacker, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenPermit("PermitToken", "PRM", 18);
		system = await deploySystem(cosigner);
		await token.mint(user.address, ethers.parseEther("10000"));
		await setupPermit2Approval(token, user);
	});

	const buildData = (uuid, amount, to = null) => ({
		uuid,
		from: user.address,
		to: to ?? merchant.address,
		tokenAddress: token.target,
		amount,
	});

	const makePermit2 = async (uuid, allowance, forSubscription = false) => {
		const { timestamp } = await provider.getBlock("latest");
		const spender = forSubscription
			? await predictProxyForUuid(system, uuid)
			: await system.getAddress();
		return buildPermit2Data(user, {
			token: token.target,
			amount: allowance,
			expiration: timestamp + ONE_YEAR,
			nonce: 0,
			spender,
			sigDeadline: timestamp + 3600,
		});
	};

	// Witness-bound Permit2 data for the trustless one-time processTokenPayment (gasAmount = 0).
	// The signed amount must equal data.amount; the witness fee fields mirror `fees`.
	const makePermitWitness = async (uuid, amount, fees) => {
		const { timestamp } = await provider.getBlock("latest");
		return buildPermit2WitnessData(user, {
			token: token.target,
			amount,
			nonce: ethers.toBigInt(ethers.randomBytes(32)),
			deadline: timestamp + ONE_YEAR,
			spender: await system.getAddress(),
			witness: {
				to: merchant.address,
				gasAmount: 0n,
				platformFeeBps: fees.platformFeeBps,
				organization: fees.organizationFee.organization,
				organizationFeeBps: fees.organizationFee.feeBps,
				referrer: fees.referrerFee.referrer,
				referrerBps: fees.referrerFee.feeBps,
				referrerDeadline: fees.referrerFee.deadline,
				uuid,
			},
		});
	};

	describe("processTokenPayment (one-time, Permit2)", () => {
		it("pays the referrer from the platform's share, merchant unchanged", async () => {
			const amount = ethers.parseEther("100");
			const platformBps = 500;
			const referrerBps = 4000;
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			const farDeadline = (await provider.getBlock("latest")).timestamp + 365 * 86400;

			const data = buildData(uuid, amount);
			const fees = {
				platformFeeBps: platformBps,
				organizationFee: { organization: ZA, feeBps: 0 },
				referrerFee: { referrer: referrer.address, feeBps: referrerBps, deadline: farDeadline },
			};
			const permitData = await makePermitWitness(uuid, amount, fees);

			const beforeOwner = await token.balanceOf(owner.address);
			const beforeReferrer = await token.balanceOf(referrer.address);
			const beforeMerchant = await token.balanceOf(merchant.address);

			await system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp);

			const grossPlatform = (amount * BigInt(platformBps)) / 10000n;
			const referrerCut = (grossPlatform * BigInt(referrerBps)) / 10000n;
			const netPlatform = grossPlatform - referrerCut;
			const merchantCut = amount - grossPlatform;

			expect(await token.balanceOf(referrer.address)).to.eq(beforeReferrer + referrerCut);
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + merchantCut);
			// gasAmount = 0, so the owner receives exactly the net platform fee (no separate gas refund).
			expect(await token.balanceOf(owner.address)).to.eq(beforeOwner + netPlatform);
		});

		it("referrerBps == 0 is a no-op (referrer balance unchanged)", async () => {
			const amount = ethers.parseEther("100");
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");

			const data = buildData(uuid, amount);
			const fees = buildFees({ referrer: referrer.address, referrerBps: 0 });
			const permitData = await makePermitWitness(uuid, amount, fees);

			const beforeReferrer = await token.balanceOf(referrer.address);
			await system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp);
			expect(await token.balanceOf(referrer.address)).to.eq(beforeReferrer);
		});

		it("rejects DuplicateFeeRecipient when referrer == owner", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const amount = ethers.parseEther("100");
			const data = buildData(uuid, amount);
			const fees = {
				platformFeeBps: 100,
				organizationFee: { organization: ZA, feeBps: 0 },
				referrerFee: { referrer: owner.address, feeBps: 2000, deadline: 0 },
			};
			const permitData = await makePermitWitness(uuid, amount, fees);
			await expect(
				system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "DuplicateFeeRecipient");
		});

		it("rejects DuplicateFeeRecipient when referrer == organization (both active)", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			const amount = ethers.parseEther("100");
			const data = buildData(uuid, amount);
			const fees = {
				platformFeeBps: 100,
				organizationFee: { organization: org.address, feeBps: 250 },
				referrerFee: { referrer: org.address, feeBps: 2000, deadline: 0 },
			};
			const permitData = await makePermitWitness(uuid, amount, fees);
			await expect(
				system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "DuplicateFeeRecipient");
		});

		it("rejects ReferrerFeePercentageTooHigh when bps > 5000", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			const amount = ethers.parseEther("100");
			const data = buildData(uuid, amount);
			const fees = {
				platformFeeBps: 100,
				organizationFee: { organization: ZA, feeBps: 0 },
				referrerFee: { referrer: referrer.address, feeBps: 5001, deadline: 0 },
			};
			const permitData = await makePermitWitness(uuid, amount, fees);
			await expect(
				system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "ReferrerFeePercentageTooHigh");
		});

		it("rejects InvalidAddress when referrer bps > 0 but address is zero", async () => {
			const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
			const amount = ethers.parseEther("100");
			const data = buildData(uuid, amount);
			const fees = {
				platformFeeBps: 100,
				organizationFee: { organization: ZA, feeBps: 0 },
				referrerFee: { referrer: ZA, feeBps: 2000, deadline: 0 },
			};
			const permitData = await makePermitWitness(uuid, amount, fees);
			await expect(
				system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});
	});

	describe("processPayment (one-time, native ETH)", () => {
		it("pays the referrer from the platform's share in ETH", async () => {
			const amount = ethers.parseEther("1");
			const platformBps = 500;
			const referrerBps = 4000;
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			const now = (await provider.getBlock("latest")).timestamp;
			const farDeadline = now + 365 * 86400;
			const paymentDeadline = now + 3600;
			const fees = {
				platformFeeBps: platformBps,
				organizationFee: { organization: ZA, feeBps: 0 },
				referrerFee: { referrer: referrer.address, feeBps: referrerBps, deadline: farDeadline },
			};

			const ownerSig = await signProcessPayment(system, owner, {
				merchant: merchant.address,
				uuid,
				value: amount,
				deadline: paymentDeadline,
				platformFeeBps: platformBps,
				organization: ZA,
				organizationFeeBps: 0,
				referrer: referrer.address,
				referrerBps,
				referrerDeadline: farDeadline,
			});

			const beforeOwner = await provider.getBalance(owner.address);
			const beforeReferrer = await provider.getBalance(referrer.address);
			const beforeMerchant = await provider.getBalance(merchant.address);

			await system.connect(user).processPayment(
				merchant.address, uuid, fees, paymentDeadline,
				{ v: ownerSig.v, r: ownerSig.r, s: ownerSig.s },
				{ value: amount },
			);

			const grossPlatform = (amount * BigInt(platformBps)) / 10000n;
			const referrerCut = (grossPlatform * BigInt(referrerBps)) / 10000n;
			const netPlatform = grossPlatform - referrerCut;
			const merchantCut = amount - grossPlatform;

			expect(await provider.getBalance(referrer.address)).to.eq(beforeReferrer + referrerCut);
			expect(await provider.getBalance(merchant.address)).to.eq(beforeMerchant + merchantCut);
			expect(await provider.getBalance(owner.address)).to.eq(beforeOwner + netPlatform);
		});
	});

	describe("Subscriptions", () => {
		async function createSubWithReferrer({ uuid, refAddress, refBps, refDeadline }) {
			const permit2Data = await makePermit2(uuid, ethers.parseEther("1000"), /*forSubscription=*/ true);
			const data = buildData(uuid, ethers.parseEther("1"));
			const userSig = await signCreateSubscription(system, user, {
				to: merchant.address,
				tokenAddress: token.target,
				frequency: SEVEN_DAYS,
				uuid,
				organization: org.address,
				referrer: refAddress,
				referrerBps: refBps,
				referrerDeadline: refDeadline,
				sessionSigner: ZA,
				mode: SettleMode.Regular,
				maxAmountPerCycle: ethers.parseEther("1000"),
			});
			const fees = {
				platformFeeBps: 0,
				organizationFee: { organization: org.address, feeBps: 0 },
				referrerFee: { referrer: refAddress, feeBps: refBps, deadline: refDeadline },
			};
			await system.createSubscription({
				data,
				maxAmountPerCycle: ethers.parseEther("1000"),
				frequency: SEVEN_DAYS,
				mode: SettleMode.Regular,
				sessionSigner: ZA,
				permit2Data,
				fees,
				userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
			}, getTokenPrice());
		}

		const subFees = ({ platformBps, refAddress, refBps, refDeadline }) => ({
			platformFeeBps: platformBps,
			organizationFee: { organization: org.address, feeBps: 0 },
			referrerFee: { referrer: refAddress, feeBps: refBps, deadline: refDeadline },
		});

		it("creates with referrer + deadline; execute pays referrer", async () => {
			const uuid = uuidToBytes16("88888888-1111-1111-1111-111111111111");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 30 * 86400;
			await createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 3000, refDeadline: deadline });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			const amount = ethers.parseEther("100");
			const platformBps = 500;
			const beforeReferrer = await token.balanceOf(referrer.address);

			await system.executeSubscription(
				buildData(uuid, amount),
				SEVEN_DAYS,
				subFees({ platformBps, refAddress: referrer.address, refBps: 3000, refDeadline: deadline }),
				getTokenPrice(),
			);

			const grossPlatform = (amount * BigInt(platformBps)) / 10000n;
			const referrerCut = (grossPlatform * 3000n) / 10000n;
			expect(await token.balanceOf(referrer.address)).to.eq(beforeReferrer + referrerCut);
		});

		it("executes silently without paying referrer after the deadline passes", async () => {
			const uuid = uuidToBytes16("88888888-2222-2222-2222-222222222222");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + SEVEN_DAYS + 100;
			await createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 3000, refDeadline: deadline });

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			await system.executeSubscription(
				buildData(uuid, ethers.parseEther("10")),
				SEVEN_DAYS,
				subFees({ platformBps: 500, refAddress: referrer.address, refBps: 3000, refDeadline: deadline }),
				getTokenPrice(),
			);

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1000]);
			await provider.send("evm_mine", []);

			const beforeReferrer = await token.balanceOf(referrer.address);
			await system.executeSubscription(
				buildData(uuid, ethers.parseEther("10")),
				SEVEN_DAYS,
				subFees({ platformBps: 500, refAddress: referrer.address, refBps: 3000, refDeadline: deadline }),
				getTokenPrice(),
			);
			expect(await token.balanceOf(referrer.address)).to.eq(beforeReferrer);
		});

		it("rejects subscription creation with a referrer deadline in the past", async () => {
			const uuid = uuidToBytes16("88888888-3333-3333-3333-333333333333");
			const pastDeadline = (await provider.getBlock("latest")).timestamp - 1;
			await expect(
				createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 1000, refDeadline: pastDeadline }),
			).to.be.revertedWithCustomError(system, "InvalidReferrerDeadline");
		});

		it("digest mismatch: tampered referrer address is rejected at execute", async () => {
			const uuid = uuidToBytes16("88888888-4444-4444-4444-444444444444");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 30 * 86400;
			await createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 3000, refDeadline: deadline });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			await expect(
				system.executeSubscription(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS,
					subFees({ platformBps: 500, refAddress: attacker.address, refBps: 3000, refDeadline: deadline }),
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("digest mismatch: tampered referrer BPS is rejected", async () => {
			const uuid = uuidToBytes16("88888888-5555-5555-5555-555555555555");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 30 * 86400;
			await createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 3000, refDeadline: deadline });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			await expect(
				system.executeSubscription(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS,
					subFees({ platformBps: 500, refAddress: referrer.address, refBps: 4000, refDeadline: deadline }),
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("digest mismatch: tampered referrer deadline is rejected", async () => {
			const uuid = uuidToBytes16("88888888-6666-6666-6666-666666666666");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 30 * 86400;
			await createSubWithReferrer({ uuid, refAddress: referrer.address, refBps: 3000, refDeadline: deadline });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 1]);
			await provider.send("evm_mine", []);

			await expect(
				system.executeSubscription(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS,
					subFees({ platformBps: 500, refAddress: referrer.address, refBps: 3000, refDeadline: deadline + 1 }),
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});
	});
});
