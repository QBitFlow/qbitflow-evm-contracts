const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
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

describe("rotateSessionSigner", () => {
	let owner, user, merchant, org, sessionK1, sessionK2, cosigner, attacker;
	let token, system;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, sessionK1, sessionK2, cosigner, attacker] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenPermit("PermitToken", "PRM", 18);
		system = await deploySystem(cosigner);
		await token.mint(user.address, ethers.parseEther("10000"));
		await setupPermit2Approval(token, user);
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

	async function createX402Sub(uuid, sessionSignerAddr) {
		const permit2Data = await makePermit2(uuid, ethers.parseEther("1000"));
		const data = { uuid, from: user.address, to: merchant.address, tokenAddress: token.target, amount: ethers.parseEther("1") };
		const userSig = await signCreateSubscription(system, user, {
			to: merchant.address, tokenAddress: token.target, frequency: SEVEN_DAYS, uuid,
			organization: org.address, sessionSigner: sessionSignerAddr, mode: SettleMode.X402,
			maxAmountPerCycle: ethers.parseEther("1000"),
		});

		await system.createSubscription({
			data,
			maxAmountPerCycle: ethers.parseEther("1000"),
			frequency: SEVEN_DAYS,
			mode: SettleMode.X402,
			sessionSigner: sessionSignerAddr,
			permit2Data,
			fees: buildFees({ organization: org.address }),
			userSig: { v: userSig.v, r: userSig.r, s: userSig.s },
		}, getTokenPrice());
	}

	const buildData = (uuid) => ({
		uuid, from: user.address, to: merchant.address, tokenAddress: token.target, amount: 0n,
	});

	const rotFees = () => buildFees({ organization: org.address });

	it("plain rotation: digest is rewritten — subsequent settles must use the new signer", async () => {
		const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
		await createX402Sub(uuid, sessionK1.address);

		const nonce = await system.nonceOf(user.address);
		const sig = await signRotateSessionSigner(system, user, { uuid, newSessionSigner: sessionK2.address, nonce });

		await expect(
			system.rotateSessionSigner(
				uuid,
				buildData(uuid),
				SEVEN_DAYS,
				rotFees(),
				sessionK1.address,
				sessionK2.address,
				nonce,
				{ v: sig.v, r: sig.r, s: sig.s },
				EMPTY_SETTLE,
				false,
				getTokenPrice(),
			),
		).to.emit(system, "SessionSignerRotated").withArgs(uuid, sessionK1.address, sessionK2.address, false);
	});

	it("rotation to 0x0 succeeds (user-signs-receipts-directly mode)", async () => {
		const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
		await createX402Sub(uuid, sessionK1.address);

		const nonce = await system.nonceOf(user.address);
		const sig = await signRotateSessionSigner(system, user, { uuid, newSessionSigner: ZA, nonce });

		await system.rotateSessionSigner(
			uuid, buildData(uuid), SEVEN_DAYS, rotFees(),
			sessionK1.address, ZA, nonce,
			{ v: sig.v, r: sig.r, s: sig.s },
			EMPTY_SETTLE, false, getTokenPrice(),
		);
	});

	it("reverts InvalidSigner when data.from doesn't match subscription.signer", async () => {
		const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
		await createX402Sub(uuid, sessionK1.address);

		const nonce = await system.nonceOf(attacker.address);
		const sig = await signRotateSessionSigner(system, attacker, { uuid, newSessionSigner: sessionK2.address, nonce });

		const dataFromAttacker = { uuid, from: attacker.address, to: merchant.address, tokenAddress: token.target, amount: 0n };
		await expect(
			system.rotateSessionSigner(
				uuid, dataFromAttacker, SEVEN_DAYS, rotFees(),
				sessionK1.address, sessionK2.address, nonce,
				{ v: sig.v, r: sig.r, s: sig.s },
				EMPTY_SETTLE, false, getTokenPrice(),
			),
		).to.be.revertedWithCustomError(system, "InvalidSigner");
	});

	it("reverts InvalidSignature when signed by the wrong key", async () => {
		const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
		await createX402Sub(uuid, sessionK1.address);

		const nonce = await system.nonceOf(user.address);
		const badSig = await signRotateSessionSigner(system, attacker, { uuid, newSessionSigner: sessionK2.address, nonce });

		await expect(
			system.rotateSessionSigner(
				uuid, buildData(uuid), SEVEN_DAYS, rotFees(),
				sessionK1.address, sessionK2.address, nonce,
				{ v: badSig.v, r: badSig.r, s: badSig.s },
				EMPTY_SETTLE, false, getTokenPrice(),
			),
		).to.be.revertedWithCustomError(system, "InvalidSignature");
	});

	it("rejects nonce replay", async () => {
		const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
		await createX402Sub(uuid, sessionK1.address);

		const nonce = await system.nonceOf(user.address);
		const sig = await signRotateSessionSigner(system, user, { uuid, newSessionSigner: sessionK2.address, nonce });
		await system.rotateSessionSigner(
			uuid, buildData(uuid), SEVEN_DAYS, rotFees(),
			sessionK1.address, sessionK2.address, nonce,
			{ v: sig.v, r: sig.r, s: sig.s },
			EMPTY_SETTLE, false, getTokenPrice(),
		);

		await expect(
			system.rotateSessionSigner(
				uuid, buildData(uuid), SEVEN_DAYS, rotFees(),
				sessionK1.address, sessionK2.address, nonce,
				{ v: sig.v, r: sig.r, s: sig.s },
				EMPTY_SETTLE, false, getTokenPrice(),
			),
		).to.be.revertedWithCustomError(system, "InvalidSignature");
	});

	it("reverts SubscriptionNotActive on a deleted sub", async () => {
		const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
		await createX402Sub(uuid, sessionK1.address);

		await system.forceCancelSubscription(uuid);

		const nonce = await system.nonceOf(user.address);
		const sig = await signRotateSessionSigner(system, user, { uuid, newSessionSigner: sessionK2.address, nonce });

		await expect(
			system.rotateSessionSigner(
				uuid, buildData(uuid), SEVEN_DAYS, rotFees(),
				sessionK1.address, sessionK2.address, nonce,
				{ v: sig.v, r: sig.r, s: sig.s },
				EMPTY_SETTLE, false, getTokenPrice(),
			),
		).to.be.revertedWithCustomError(system, "SubscriptionNotActive");
	});
});
