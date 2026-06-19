const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	signCancelSubscription,
	buildReceiptLeaf,
	buildMerkleTree,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;
const ZH = ethers.ZeroHash;

describe("x402 batched settlement", () => {
	let owner, user, merchant, org, sessionKey, cosigner, attacker;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, sessionKey, cosigner, attacker] = await ethers.getSigners();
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

	async function createX402Sub({
		uuid,
		sessionSignerAddr = sessionKey.address,
		maxAmountPerCycle = ethers.parseEther("1000"),
		frequency = SEVEN_DAYS,
		allowance = ethers.parseEther("1000"),
		referrer = EMPTY_REFERRER,
		orgFeeBps = 0,
	}) {
		const permit2Data = await makePermit2(uuid, allowance);
		const data = buildData(uuid, ethers.parseEther("1"));
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address,
			tokenAddress: token.target,
			frequency,
			uuid,
			organization: org.address,
			referrer: referrer.referrer,
			referrerBps: referrer.feeBps,
			referrerDeadline: referrer.deadline,
			sessionSigner: sessionSignerAddr,
			mode: SettleMode.X402,
			maxAmountPerCycle,
		});

		const fees = {
			platformFeeBps: 0,
			organizationFee: { organization: org.address, feeBps: orgFeeBps },
			referrerFee: referrer,
		};

		const terms = {
			data,
			maxAmountPerCycle,
			frequency,
			mode: SettleMode.X402,
			sessionSigner: sessionSignerAddr,
			permit2Data,
			fees,
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		};
		await system.createSubscription(terms, getTokenPrice());
		return { terms };
	}

	function makeReceipt({ uuid, nonce, amount, requestHash = ZH, expiry, sessionSignerAddr }) {
		return { uuid, nonce, expiry, amount, requestHash, sessionSigner: sessionSignerAddr };
	}

	describe("happy path", () => {
		it("settles a batch with merkle root; balances move correctly; event matches", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			await createX402Sub({ uuid });

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const expiry = (await provider.getBlock("latest")).timestamp + 3600;
			const receipts = [
				makeReceipt({ uuid, nonce: 0, amount: ethers.parseEther("10"), expiry, sessionSignerAddr: sessionKey.address }),
				makeReceipt({ uuid, nonce: 1, amount: ethers.parseEther("20"), expiry, sessionSignerAddr: sessionKey.address }),
				makeReceipt({ uuid, nonce: 2, amount: ethers.parseEther("30"), expiry, sessionSignerAddr: sessionKey.address }),
			];
			const leaves = receipts.map(buildReceiptLeaf);
			const { root } = buildMerkleTree(leaves);
			const totalAmount = receipts.reduce((s, r) => s + r.amount, 0n);

			const beforeMerchant = await token.balanceOf(merchant.address);
			const fees = buildFees({ platformFeeBps: 500, organization: org.address });

			await expect(
				system.settleX402Batch(
					buildData(uuid, totalAmount),
					SEVEN_DAYS,
					fees,
					sessionKey.address,
					0, 2, root,
					getTokenPrice(),
				),
			).to.emit(system, "X402BatchSettled");

			const platformFee = (totalAmount * 500n) / 10000n;
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + totalAmount - platformFee);

			const state = await system.getSubscription(uuid);
			expect(state.nextNonce).to.eq(3);
		});

		it("works with sessionSigner=0x0 (user signs directly)", async () => {
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
			await createX402Sub({ uuid, sessionSignerAddr: ZA });

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const expiry = (await provider.getBlock("latest")).timestamp + 3600;
			const receipts = [
				makeReceipt({ uuid, nonce: 0, amount: ethers.parseEther("5"), expiry, sessionSignerAddr: ZA }),
			];
			const { root } = buildMerkleTree(receipts.map(buildReceiptLeaf));
			const fees = buildFees({ platformFeeBps: 500, organization: org.address });

			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("5")),
					SEVEN_DAYS, fees,
					ZA,
					0, 0, root,
					getTokenPrice(),
				),
			).to.not.be.reverted;
		});
	});

	describe("mode + window enforcement", () => {
		it("reverts WrongSettleMode if subscription is Regular", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const permit2Data = await makePermit2(uuid, ethers.parseEther("1000"));
			const userSig = await signCreateSubscription(system, user, {
				to: merchant.address, tokenAddress: token.target, frequency: SEVEN_DAYS, uuid,
				organization: org.address, sessionSigner: ZA, mode: SettleMode.Regular,
				maxAmountPerCycle: ethers.parseEther("1000"),
			});
			await system.createSubscription({
				data: buildData(uuid, ethers.parseEther("1")),
				maxAmountPerCycle: ethers.parseEther("1000"),
				frequency: SEVEN_DAYS,
				mode: SettleMode.Regular,
				sessionSigner: ZA,
				permit2Data,
				fees: buildFees({ organization: org.address }),
				userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
			}, getTokenPrice());

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, ZH,
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "WrongSettleMode");
		});

		it("executeSubscription reverts WrongSettleMode on an X402 sub", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			await createX402Sub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.executeSubscription(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "WrongSettleMode");
		});

		it("reverts PaymentNotDueYet when settled before nextPaymentDue", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			await createX402Sub({ uuid });

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("1")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, ZH,
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "PaymentNotDueYet");
		});
	});

	describe("nonce range validation", () => {
		it("accepts firstNonce > subscription.nextNonce (loose >= check; relayer can skip burned nonces)", async () => {
			const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
			await createX402Sub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					1, 2, ZH,
					getTokenPrice(),
				),
			).to.not.be.reverted;
		});

		it("reverts InvalidNonceRange if firstNonce < subscription.nextNonce (rewind)", async () => {
			const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666667");
			await createX402Sub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await system.settleX402Batch(
				buildData(uuid, ethers.parseEther("10")),
				SEVEN_DAYS, fees,
				sessionKey.address,
				0, 4, ZH,
				getTokenPrice(),
			);
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					2, 5, ZH,
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "InvalidNonceRange");
		});

		it("accepts a single-receipt batch (firstNonce == lastNonce)", async () => {
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			await createX402Sub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, ZH,
					getTokenPrice(),
				),
			).to.not.be.reverted;
		});

		it("advances nextNonce by (lastNonce - firstNonce + 1)", async () => {
			const uuid = uuidToBytes16("88888888-8888-8888-8888-888888888888");
			await createX402Sub({ uuid });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await system.settleX402Batch(
				buildData(uuid, ethers.parseEther("1")),
				SEVEN_DAYS, fees,
				sessionKey.address,
				0, 4, ZH,
				getTokenPrice(),
			);
			expect((await system.getSubscription(uuid)).nextNonce).to.eq(5);
		});
	});

	describe("cap + allowance honoring", () => {
		it("reverts MaxAmountPerCycleExceeded if data.amount + cycleUsed >= maxAmountPerCycle", async () => {
			const uuid = uuidToBytes16("99999999-9999-9999-9999-999999999999");
			await createX402Sub({ uuid, maxAmountPerCycle: ethers.parseEther("100") });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("100")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, ZH,
					getTokenPrice(),
				),
			).to.be.revertedWithCustomError(system, "MaxAmountPerCycleExceeded");
		});

		it("reverts when data.amount > Permit2 allowance to the proxy (insufficient)", async () => {
			const uuid = uuidToBytes16("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA");
			// maxAmountPerCycle <= allowance is enforced by the create flow (AllowanceTooLow).
			// We pick a low max + matching allowance, then try to spend MORE than allowance.
			await createX402Sub({ uuid, allowance: ethers.parseEther("50"), maxAmountPerCycle: ethers.parseEther("50") });
			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("100")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, ZH,
					getTokenPrice(),
				),
			).to.be.reverted;
		});
	});

	describe("stopped + final-batch flow", () => {
		it("final batch after cancel settles, then deletes the subscription", async () => {
			const uuid = uuidToBytes16("FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF");
			await createX402Sub({ uuid });

			const cancelSig = await signCancelSubscription(system, user, uuid);
			await system.cancelPayAsYouGoSubscription(uuid, cancelSig);

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const root = ethers.keccak256(ethers.toUtf8Bytes("final"));
			const fees = buildFees({ platformFeeBps: 500, organization: org.address });
			await expect(
				system.settleX402Batch(
					buildData(uuid, ethers.parseEther("10")),
					SEVEN_DAYS, fees,
					sessionKey.address,
					0, 0, root,
					getTokenPrice(),
				),
			).to.emit(system, "X402BatchSettled").and.to.emit(system, "SubscriptionCancelled");

			expect((await system.getSubscription(uuid)).active).to.eq(false);
		});
	});

	describe("fee splits in batched mode", () => {
		it("platform / org / referrer / merchant split correctly", async () => {
			const uuid = uuidToBytes16("12121212-1212-1212-1212-121212121212");
			const now = (await provider.getBlock("latest")).timestamp;
			const refDeadline = now + 30 * 86400;
			const refStruct = { referrer: attacker.address, feeBps: 3000, deadline: refDeadline };

			await createX402Sub({
				uuid,
				referrer: refStruct,
				orgFeeBps: 250,
			});

			await provider.send("evm_increaseTime", [SEVEN_DAYS + 10]);
			await provider.send("evm_mine", []);

			const totalAmount = ethers.parseEther("100");
			const root = ethers.keccak256(ethers.toUtf8Bytes("root2"));

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOrg = await token.balanceOf(org.address);
			const beforeReferrer = await token.balanceOf(attacker.address);

			const fees = {
				platformFeeBps: 500,
				organizationFee: { organization: org.address, feeBps: 250 },
				referrerFee: refStruct,
			};
			await system.settleX402Batch(
				buildData(uuid, totalAmount),
				SEVEN_DAYS, fees,
				sessionKey.address,
				0, 0, root,
				getTokenPrice(),
			);

			const gross = (totalAmount * 500n) / 10000n;
			const refCut = (gross * 3000n) / 10000n;
			const orgCut = ((totalAmount - gross) * 250n) / 10000n;

			expect(await token.balanceOf(attacker.address)).to.eq(beforeReferrer + refCut);
			expect(await token.balanceOf(org.address)).to.eq(beforeOrg + orgCut);
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + totalAmount - gross - orgCut);
		});
	});
});
