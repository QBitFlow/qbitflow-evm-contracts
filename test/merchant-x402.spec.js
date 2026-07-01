const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signCancelSubscription,
	signRotateSessionSigner,
	signBatchAttestation,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;
const ZH = ethers.ZeroHash;

// MerchantX402: merchant-attested PAYG. The `sessionSigner` is the merchant's key (the merchant
// signs each usage report off-chain; the backend folds them into a merkle root). On-chain the
// settle is identical to settleX402Batch except the mode + emitted event. Key rotation is
// merchant-authorized (rotateMerchantSigner).
describe("MerchantX402 settlement", () => {
	let owner, user, merchant, org, merchantKey2, cosigner, attacker;
	let token, system, provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, merchantKey2, cosigner, attacker] = await ethers.getSigners();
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

	// MerchantX402 sub: sessionSigner is the merchant's signing key.
	async function createMerchantSub({
		uuid,
		sessionSignerAddr = merchant.address,
		maxAmountPerCycle = ethers.parseEther("1000"),
		frequency = SEVEN_DAYS,
		allowance = ethers.parseEther("1000"),
	}) {
		const permit2Data = await makePermit2(uuid, allowance);
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address,
			tokenAddress: token.target,
			frequency,
			uuid,
			organization: org.address,
			sessionSigner: sessionSignerAddr,
			mode: SettleMode.MerchantX402,
			maxAmountPerCycle,
		});
		await system.createSubscription({
			data: buildData(uuid, ethers.parseEther("1")),
			maxAmountPerCycle,
			frequency,
			mode: SettleMode.MerchantX402,
			sessionSigner: sessionSignerAddr,
			permit2Data,
			fees: buildFees({ organization: org.address }),
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		}, getTokenPrice());
	}

	const settleFees = (feeBps = 500) => buildFees({ platformFeeBps: feeBps, organization: org.address });

	describe("happy path", () => {
		it("settles a merchant batch; balances move; emits MerchantX402BatchSettled", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			await createMerchantSub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const amount = ethers.parseEther("60");
			const root = ethers.keccak256(ethers.toUtf8Bytes("merchant-batch"));
			const beforeMerchant = await token.balanceOf(merchant.address);

			await expect(
				system.settleMerchantX402Batch(
					buildData(uuid, amount), SEVEN_DAYS, settleFees(),
					merchant.address, 0, 2, root, getTokenPrice(),
				),
			).to.emit(system, "MerchantX402BatchSettled");

			const fee = (amount * 500n) / 10000n;
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + amount - fee);
			expect((await system.getSubscription(uuid)).nextNonce).to.eq(3);
		});
	});

	describe("mode enforcement", () => {
		it("settleX402Batch reverts WrongSettleMode on a MerchantX402 sub", async () => {
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
			await createMerchantSub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, settleFees(),
					merchant.address, 0, 0, ZH, getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "WrongSettleMode");
		});

		it("settleMerchantX402Batch reverts WrongSettleMode on an X402 sub", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const permit2Data = await makePermit2(uuid, ethers.parseEther("1000"));
			const userSig = await signCreateSubscription(system, user, {
				to: merchant.address, tokenAddress: token.target, frequency: SEVEN_DAYS, uuid,
				organization: org.address, sessionSigner: merchant.address, mode: SettleMode.X402,
				maxAmountPerCycle: ethers.parseEther("1000"),
			});
			await system.createSubscription({
				data: buildData(uuid, ethers.parseEther("1")),
				maxAmountPerCycle: ethers.parseEther("1000"),
				frequency: SEVEN_DAYS,
				mode: SettleMode.X402,
				sessionSigner: merchant.address,
				permit2Data,
				fees: buildFees({ organization: org.address }),
				userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
			}, getTokenPrice());
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			await expect(
				system.settleMerchantX402Batch(
					buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, settleFees(),
					merchant.address, 0, 0, ZH, getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "WrongSettleMode");
		});
	});

	describe("stopped + final-batch flow", () => {
		it("final batch after cancel settles, then deletes the subscription", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			await createMerchantSub({ uuid });

			const cancelSig = await signCancelSubscription(system, user, uuid);
			await system.cancelPayAsYouGoSubscription(uuid, cancelSig);

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			await expect(
				system.settleMerchantX402Batch(
					buildData(uuid, ethers.parseEther("10")), SEVEN_DAYS, settleFees(),
					merchant.address, 0, 0, ethers.keccak256(ethers.toUtf8Bytes("final")), getTokenPrice(),
				),
			).to.emit(system, "MerchantX402BatchSettled").and.to.emit(system, "SubscriptionCancelled");

			expect((await system.getSubscription(uuid)).active).to.eq(false);
		});
	});

	describe("rotateMerchantSigner (merchant-authorized)", () => {
		const EMPTY_SETTLE = { amount: 0, firstNonce: 0, lastNonce: 0, merkleRoot: ZH, attestation: "0x" };

		it("merchant rotates its own signing key (plain)", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			await createMerchantSub({ uuid, sessionSignerAddr: merchant.address });

			const merchantSig = await signRotateSessionSigner(system, merchant, {
				uuid, newSessionSigner: merchantKey2.address, nonce: 0,
			});

			await expect(
				system.rotateMerchantSigner(
					uuid, buildData(uuid, 0), SEVEN_DAYS, buildFees({ organization: org.address }),
					merchant.address, merchantKey2.address, 0,
					{ v: merchantSig.v, r: merchantSig.r, s: merchantSig.s },
					EMPTY_SETTLE, false, getTokenPrice(),
				),
			).to.emit(system, "SessionSignerRotated");
		});

		it("rejects a non-merchant (subscriber) signature", async () => {
			const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
			await createMerchantSub({ uuid, sessionSignerAddr: merchant.address });

			// Subscriber signs the rotation — must be rejected (authority is the merchant).
			const userSig = await signRotateSessionSigner(system, user, {
				uuid, newSessionSigner: merchantKey2.address, nonce: 0,
			});

			await expect(
				system.rotateMerchantSigner(
					uuid, buildData(uuid, 0), SEVEN_DAYS, buildFees({ organization: org.address }),
					merchant.address, merchantKey2.address, 0,
					{ v: userSig.v, r: userSig.r, s: userSig.s },
					EMPTY_SETTLE, false, getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});
	});

	// The security-critical property: rotation atomic-settle uses a cumulative (non-reset) cap, so
	// repeated rotate+settle within a period can never bill more than maxAmountPerCycle. It also
	// rolls the period (nextPaymentDue = now + frequency) so a normal settle can't fire right after
	// and double-bill across the boundary (the MerchantX402 ~2× leak fix).
	describe("atomic-settle rate limit", () => {
		it("cumulative cap holds across repeated rotate+atomic-settle; nextPaymentDue advances", async () => {
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			const cap = ethers.parseEther("100");
			await createMerchantSub({ uuid, sessionSignerAddr: merchant.address, maxAmountPerCycle: cap });

			const dueBefore = (await system.getSubscription(uuid)).nextPaymentDue;
			const fees = settleFees();
			const root = ethers.keccak256(ethers.toUtf8Bytes("batch"));
			const amount = ethers.parseEther("60");

			// Atomic settle #1 (period NOT elapsed — guard bypassed). 60 < 100 → ok.
			const att1 = await signBatchAttestation(system, merchant, {
				uuid, firstNonce: 0, lastNonce: 0, totalAmount: amount, receiptsMerkleRoot: root,
			});
			const rot1 = await signRotateSessionSigner(system, merchant, {
				uuid, newSessionSigner: merchantKey2.address, nonce: 0,
			});
			await expect(
				system.rotateMerchantSigner(
					uuid, buildData(uuid, 0), SEVEN_DAYS, fees,
					merchant.address, merchantKey2.address, 0,
					{ v: rot1.v, r: rot1.r, s: rot1.s },
					{ amount, firstNonce: 0, lastNonce: 0, merkleRoot: root, attestation: att1 },
					true, getTokenPrice(),
				),
			).to.emit(system, "MerchantX402BatchSettled");

			// Period now rolls forward on the atomic settle (L2 fix): a normal settle can't fire
			// right after, so it can't double-bill across the boundary.
			expect((await system.getSubscription(uuid)).nextPaymentDue).to.be.gt(dueBefore);

			// Atomic settle #2: cumulative 60 + 60 >= 100 → reverts (the rate limit holds even
			// though we rotated). Authority/key is now merchantKey2; merchant nonce advanced to 1.
			const att2 = await signBatchAttestation(system, merchant, {
				uuid, firstNonce: 1, lastNonce: 1, totalAmount: amount, receiptsMerkleRoot: root,
			});
			const rot2 = await signRotateSessionSigner(system, merchant, {
				uuid, newSessionSigner: merchant.address, nonce: 1,
			});
			await expect(
				system.rotateMerchantSigner(
					uuid, buildData(uuid, 0), SEVEN_DAYS, fees,
					merchantKey2.address, merchant.address, 1,
					{ v: rot2.v, r: rot2.r, s: rot2.s },
					{ amount, firstNonce: 1, lastNonce: 1, merkleRoot: root, attestation: att2 },
					true, getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "MaxAmountPerCycleExceeded");
		});
	});
});
