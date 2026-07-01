// v2: minimal proxy factory tests. v1 tested per-(user, token) pool reuse,
// available-proxy lookup, and reservation tracking on the proxy. All of that is
// gone in v2 — the factory is now ~70 lines: deterministic CREATE2 keyed on
// subscription uuid, address prediction, and an unspoofable isOwnProxy check.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { deploySystem, deployTokenPermit, predictProxyForUuid, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const {
	signCreateSubscription,
	buildPermit2Data,
	EMPTY_REFERRER,
	SettleMode,
} = require("./helpers/sigs");
const { getTokenPrice, buildFees } = require("./helpers/helpers");

const SEVEN_DAYS = 7 * 86400;
const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;

describe("QBitFlowProxyFactory (v2 minimal)", () => {
	let owner, user, merchant, org, cosigner;
	let token, system, factory;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, org, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenPermit("PermitToken", "PRM", 18);
		system = await deploySystem(cosigner);
		factory = await ethers.getContractAt("QBitFlowProxyFactory", await system.factory());

		await token.mint(user.address, ethers.parseEther("10000"));
		await setupPermit2Approval(token, user);
	});

	const buildData = (uuid, amount) => ({
		uuid, from: user.address, to: merchant.address, tokenAddress: token.target, amount,
	});

	async function createRegularSub(uuid, permit2Nonce = 0) {
		const proxy = await predictProxyForUuid(system, uuid);
		const { timestamp } = await provider.getBlock("latest");
		const permit2Data = await buildPermit2Data(user, {
			token: token.target,
			amount: ethers.parseEther("1000"),
			expiration: timestamp + ONE_YEAR,
			nonce: permit2Nonce,
			spender: proxy,
			sigDeadline: timestamp + 3600,
		});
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
		return proxy;
	}

	describe("predictProxy", () => {
		it("returns the same address for the same uuid (deterministic CREATE2)", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			const a = await factory.predictProxy(uuid);
			const b = await factory.predictProxy(uuid);
			expect(a).to.eq(b);
		});

		it("returns DIFFERENT addresses for different uuids", async () => {
			const a = await factory.predictProxy(uuidToBytes16("aaaa1111-aaaa-aaaa-aaaa-aaaaaaaaaaaa"));
			const b = await factory.predictProxy(uuidToBytes16("bbbb1111-bbbb-bbbb-bbbb-bbbbbbbbbbbb"));
			expect(a).to.not.eq(b);
		});

		it("predicted address has no code BEFORE sub creation", async () => {
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
			const predicted = await factory.predictProxy(uuid);
			expect(await provider.getCode(predicted)).to.eq("0x");
		});

		it("predicted address HAS code AFTER sub creation (CREATE2 deployed)", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const predicted = await factory.predictProxy(uuid);
			await createRegularSub(uuid);
			expect((await provider.getCode(predicted)).length).to.be.gt(2);
		});
	});

	describe("isOwnProxy", () => {
		it("returns true for a legitimate predicted address", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			const predicted = await factory.predictProxy(uuid);
			expect(await factory.isOwnProxy(predicted, uuid)).to.be.true;
		});

		it("returns false for an arbitrary address", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			expect(await factory.isOwnProxy(merchant.address, uuid)).to.be.false;
		});

		it("returns false for a legitimate proxy address but with a different uuid", async () => {
			const uuid1 = uuidToBytes16("66666666-1111-1111-1111-111111111111");
			const uuid2 = uuidToBytes16("66666666-2222-2222-2222-222222222222");
			const proxy1 = await factory.predictProxy(uuid1);
			expect(await factory.isOwnProxy(proxy1, uuid2)).to.be.false;
		});
	});

	describe("createProxy access control", () => {
		it("rejects createProxy called directly by a non-main account", async () => {
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			await expect(factory.connect(user).createProxy(uuid))
				.to.be.revertedWithCustomError(factory, "OnlyMain");
		});
	});

	describe("idempotent proxy reuse", () => {
		it("predicted address is reusable after cancel + recreate with same uuid", async () => {
			const uuid = uuidToBytes16("88888888-8888-8888-8888-888888888888");
			const predicted = await factory.predictProxy(uuid);

			await createRegularSub(uuid);
			const codeAfterCreate1 = await provider.getCode(predicted);
			expect(codeAfterCreate1.length).to.be.gt(2);

			await system.forceCancelSubscription(uuid);

			await createRegularSub(uuid, /*permit2Nonce=*/ 1);

			expect(await provider.getCode(predicted)).to.eq(codeAfterCreate1);
			expect((await system.getSubscription(uuid)).active).to.be.true;
		});
	});
});
