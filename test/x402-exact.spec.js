// processX402PaymentExact — conventional-x402 one-shot, EIP-3009 path.
// The payer signs a STANDARD EIP-3009 TransferWithAuthorization (any x402 client, no QBitFlow
// SDK) sending `value` to the QBitFlow contract. The backend quotes value = service + gasAmount;
// the contract carves out gasAmount for the operator and splits the rest (value - gasAmount)
// into platform/org/referrer fees + merchant payout. Fees are computed on the service amount
// (gas excluded). An anti-inflation guard caps gasAmount at actual-gas × factor.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenEip3009 } = require("./helpers/setup");
const { buildEip3009Auth } = require("./helpers/sigs");

const ONE_HOUR = 3600;
const ZH = ethers.ZeroHash;
// USDC-like 6-decimal units (matches tokenPriceInWei in constants.js).
const U = (x) => ethers.parseUnits(String(x), 6);
// Deterministic gas price so the anti-inflation guard's effective-gas basis is stable in tests.
const GP = ethers.parseUnits("10", "gwei");
const tx = { gasPrice: GP };

describe("processX402PaymentExact — conventional x402 (EIP-3009)", () => {
	let owner, user, merchant, organization, referrer, cosigner;
	let token, system, systemAddr, provider;

	beforeEach(async () => {
		[owner, user, merchant, organization, referrer, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenEip3009("USD Coin", "USDC", 6);
		system = await deploySystem(cosigner);
		systemAddr = await system.getAddress();
		await token.mint(user.address, U(100000));
	});

	const buildData = (uuid, amount, to = null) => ({
		uuid, from: user.address, to: to ?? merchant.address, tokenAddress: token.target, amount,
	});

	const nonceFor = (uuid) => ethers.zeroPadValue(uuid, 32);

	// Conventional EIP-3009 auth: value → QBitFlow contract.
	const auth = async (uuid, value, { validBefore, nonce, to = systemAddr } = {}) => {
		const { timestamp } = await provider.getBlock("latest");
		return buildEip3009Auth(token, user, {
			from: user.address, to, value,
			validAfter: 0,
			validBefore: validBefore ?? timestamp + ONE_HOUR,
			nonce: nonce ?? nonceFor(uuid),
		});
	};

	describe("happy path", () => {
		it("splits fees on the service amount (gas excluded); legs sum to value; emits events", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			const service = U(100), gasAmount = U(0.5), value = service + gasAmount;
			const requestHash = ethers.keccak256(ethers.toUtf8Bytes("GET /api/data?id=42"));
			const fees = buildFees({ platformFeeBps: 500, organization: organization.address, organizationFeeBps: 250 });
			const a = await auth(uuid, value);

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOrg = await token.balanceOf(organization.address);
			const beforeOwner = await token.balanceOf(owner.address);

			await expect(system.processX402PaymentExact(
				buildData(uuid, value), fees, gasAmount, a, requestHash, getTokenPrice(), tx,
			)).to.emit(system, "X402PaymentProcessed").and.to.emit(system, "GasRefundProcessed");

			// Fees on `service`, NOT value.
			const grossPlatform = (service * 500n) / 10000n;
			const orgCut = ((service - grossPlatform) * 250n) / 10000n;
			const merchantNet = service - grossPlatform - orgCut;

			expect((await token.balanceOf(organization.address)) - beforeOrg).to.eq(orgCut);
			expect((await token.balanceOf(merchant.address)) - beforeMerchant).to.eq(merchantNet);
			expect((await token.balanceOf(owner.address)) - beforeOwner).to.eq(grossPlatform + gasAmount);
			// Legs sum to the full signed value.
			expect(merchantNet + orgCut + grossPlatform + gasAmount).to.eq(value);
		});

		it("works with referrer + organization + platform fees", async () => {
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
			const service = U(100), gasAmount = U(0.5), value = service + gasAmount;
			const refDeadline = (await provider.getBlock("latest")).timestamp + 365 * 86400;
			const fees = {
				platformFeeBps: 500,
				organizationFee: { organization: organization.address, feeBps: 250 },
				referrerFee: { referrer: referrer.address, feeBps: 3000, deadline: refDeadline },
			};
			const a = await auth(uuid, value);
			const beforeReferrer = await token.balanceOf(referrer.address);

			await system.processX402PaymentExact(buildData(uuid, value), fees, gasAmount, a, ZH, getTokenPrice(), tx);

			const grossPlatform = (service * 500n) / 10000n;
			expect((await token.balanceOf(referrer.address)) - beforeReferrer).to.eq((grossPlatform * 3000n) / 10000n);
		});

		it("zero-gas (gasAmount = 0): full value is the service amount", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const value = U(50);
			const a = await auth(uuid, value);
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), buildFees({ platformFeeBps: 500 }), 0, a, ZH, getTokenPrice(), tx,
			)).to.not.be.reverted;
		});
	});

	describe("gas guard", () => {
		it("reverts GasClaimExceedsActual when gasAmount is far above actual gas", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			const service = U(100), gasAmount = U(90), value = service + gasAmount; // absurd vs real gas
			const a = await auth(uuid, value);
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), buildFees({ platformFeeBps: 500 }), gasAmount, a, ZH, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "GasClaimExceedsActual");
		});

		it("reverts when gasAmount >= value (InsufficientAllowance)", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			const value = U(10);
			const a = await auth(uuid, value);
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), buildFees(), value, a, ZH, getTokenPrice(), tx,
			)).to.be.reverted;
		});
	});

	describe("EIP-3009 semantics", () => {
		it("rejects replay of a used nonce (token enforces)", async () => {
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			const value = U(20);
			const a = await auth(uuid, value);
			await system.processX402PaymentExact(buildData(uuid, value), buildFees(), 0, a, ZH, getTokenPrice(), tx);
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), buildFees(), 0, a, ZH, getTokenPrice(), tx,
			)).to.be.reverted;
		});

		it("reverts when validBefore has passed", async () => {
			const uuid = uuidToBytes16("99999999-9999-9999-9999-999999999999");
			const value = U(10);
			const { timestamp } = await provider.getBlock("latest");
			const a = await auth(uuid, value, { validBefore: timestamp - 1 });
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), buildFees(), 0, a, ZH, getTokenPrice(), tx,
			)).to.be.reverted;
		});

		it("reverts when called by non-owner", async () => {
			const uuid = uuidToBytes16("BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB");
			const value = U(10);
			const a = await auth(uuid, value);
			await expect(system.connect(user).processX402PaymentExact(
				buildData(uuid, value), buildFees(), 0, a, ZH, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "InvalidSigner");
		});
	});

	describe("front-run recovery (rescueX402)", () => {
		it("if the auth is submitted straight to the token, settle reverts and rescueX402 distributes", async () => {
			const uuid = uuidToBytes16("CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC");
			const service = U(100), gasAmount = U(0.5), value = service + gasAmount;
			const fees = buildFees({ platformFeeBps: 500 });
			const a = await auth(uuid, value);

			// Front-run: submit the EIP-3009 auth directly to the token → funds land in the
			// QBitFlow contract, nonce consumed.
			await token.connect(referrer).transferWithAuthorization(
				user.address, systemAddr, value, a.validAfter, a.validBefore, a.nonce, a.signature,
			);
			expect(await token.balanceOf(systemAddr)).to.eq(value);

			// Normal settle now reverts (nonce used).
			await expect(system.processX402PaymentExact(
				buildData(uuid, value), fees, gasAmount, a, ZH, getTokenPrice(), tx,
			)).to.be.reverted;

			// Operator recovers: distribute the held funds with the same split math.
			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOwner = await token.balanceOf(owner.address);
			await expect(system.rescueX402(buildData(uuid, value), fees, gasAmount, ZH))
				.to.emit(system, "X402PaymentProcessed");

			const grossPlatform = (service * 500n) / 10000n;
			expect((await token.balanceOf(merchant.address)) - beforeMerchant).to.eq(service - grossPlatform);
			expect((await token.balanceOf(owner.address)) - beforeOwner).to.eq(grossPlatform + gasAmount);
			expect(await token.balanceOf(systemAddr)).to.eq(0);
		});
	});
});
