// processTokenPayment — trustless one-time ERC20 payment via Permit2 SignatureTransfer + witness.
// The payer signs ONE Permit2 message whose witness binds the merchant, the exact amount
// (service + gasAmount), the fee split, the gas slice and the uuid. The backend quotes
// amount = service + gasAmount; the contract carves out gasAmount for the operator and splits the
// rest (amount - gasAmount) into platform/org/referrer fees + merchant. Fees are on the service
// amount (gas excluded). An anti-inflation guard caps gasAmount at actual-gas × factor.
//
// NOTE: MockPermit2 stubs signature/witness verification (it enforces deadline, single-use nonce,
// and requestedAmount ≤ permitted). The witness BINDING is enforced by real Permit2 in production;
// these tests exercise the call shape, the on-chain require checks, the split math, and the guard.

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenPermit, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const { buildPermit2WitnessData } = require("./helpers/sigs");

const ONE_HOUR = 3600;
// USDC-like 6-decimal units (matches tokenPriceInWei in constants.js).
const U = (x) => ethers.parseUnits(String(x), 6);
// Deterministic gas price so the anti-inflation guard's effective-gas basis is stable in tests.
const GP = ethers.parseUnits("10", "gwei");
const tx = { gasPrice: GP };

describe("One-time token payments — Permit2 SignatureTransfer + witness (trustless)", () => {
	let owner, user, merchant, organization, referrer, cosigner;
	let token, system, systemAddr, tokenAddress, provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, organization, referrer, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenPermit("USD Coin", "USDC", 6);
		tokenAddress = await token.getAddress();
		system = await deploySystem(cosigner);
		systemAddr = await system.getAddress();
		await token.mint(user.address, U(100000));
		await setupPermit2Approval(token, user);
	});

	const buildData = (uuid, amount, to = null) => ({
		uuid, from: user.address, to: to ?? merchant.address, tokenAddress, amount,
	});

	// Build the Fee struct + matching witness-bound Permit2 data for a single signature.
	const makePermit = async (
		uuid, value, gasAmount, feeArgs = {},
		{ deadlineOffset = ONE_HOUR, signer = user, tokenOverride = null } = {},
	) => {
		const fees = buildFees(feeArgs);
		const { timestamp } = await provider.getBlock("latest");
		const deadline = timestamp + deadlineOffset;
		const permitData = await buildPermit2WitnessData(signer, {
			token: tokenOverride ?? tokenAddress,
			amount: value,
			nonce: ethers.toBigInt(ethers.randomBytes(32)), // single-use; unique per permit
			deadline,
			spender: systemAddr,
			witness: {
				to: merchant.address,
				gasAmount,
				platformFeeBps: feeArgs.platformFeeBps ?? 0,
				organization: feeArgs.organization ?? ethers.ZeroAddress,
				organizationFeeBps: feeArgs.organizationFeeBps ?? 0,
				referrer: feeArgs.referrer ?? ethers.ZeroAddress,
				referrerBps: feeArgs.referrerBps ?? 0,
				referrerDeadline: feeArgs.referrerDeadline ?? 0,
				uuid,
			},
		});
		return { fees, permitData };
	};

	describe("happy path", () => {
		it("splits fees on the service amount (gas excluded); legs sum to value; emits events", async () => {
			const uuid = uuidToBytes16("11111111-1111-1111-1111-111111111111");
			const service = U(100), gasAmount = U(0.5), value = service + gasAmount;
			const { fees, permitData } = await makePermit(uuid, value, gasAmount, {
				platformFeeBps: 500, organization: organization.address, organizationFeeBps: 250,
			});

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOrg = await token.balanceOf(organization.address);
			const beforeOwner = await token.balanceOf(owner.address);

			await expect(system.processTokenPayment(
				buildData(uuid, value), fees, gasAmount, permitData, getTokenPrice(), tx,
			)).to.emit(system, "PaymentProcessed").and.to.emit(system, "GasRefundProcessed");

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

		it("min platform fee (0.5%) is enforced when platformFeeBps is below it", async () => {
			const uuid = uuidToBytes16("01890f2f-3c8b-7a60-a2e2-9b1d3f5d7c6b");
			const service = U(100), gasAmount = 0n, value = service;
			const { fees, permitData } = await makePermit(uuid, value, gasAmount, {});

			const beforeMerchant = await token.balanceOf(merchant.address);
			await system.processTokenPayment(buildData(uuid, value), fees, gasAmount, permitData, getTokenPrice(), tx);

			const minFee = (service * 50n) / 10000n;
			expect((await token.balanceOf(merchant.address)) - beforeMerchant).to.eq(service - minFee);
		});

		it("works with referrer + organization + platform fees", async () => {
			const uuid = uuidToBytes16("22222222-2222-2222-2222-222222222222");
			const service = U(100), gasAmount = U(0.5), value = service + gasAmount;
			const refDeadline = (await provider.getBlock("latest")).timestamp + 365 * 86400;
			const { fees, permitData } = await makePermit(uuid, value, gasAmount, {
				platformFeeBps: 500,
				organization: organization.address, organizationFeeBps: 250,
				referrer: referrer.address, referrerBps: 3000, referrerDeadline: refDeadline,
			});
			const beforeReferrer = await token.balanceOf(referrer.address);

			await system.processTokenPayment(buildData(uuid, value), fees, gasAmount, permitData, getTokenPrice(), tx);

			const grossPlatform = (service * 500n) / 10000n;
			expect((await token.balanceOf(referrer.address)) - beforeReferrer).to.eq((grossPlatform * 3000n) / 10000n);
		});
	});

	describe("witness / param binding (on-chain require checks)", () => {
		it("reverts AmountMismatch when data.amount != permitted amount", async () => {
			const uuid = uuidToBytes16("33333333-3333-3333-3333-333333333333");
			const value = U(50);
			const { fees, permitData } = await makePermit(uuid, value, 0n, {});
			// Tamper data.amount so it no longer equals the signed permitted amount.
			await expect(system.processTokenPayment(
				buildData(uuid, value + 1n), fees, 0n, permitData, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "AmountMismatch");
		});

		it("reverts InvalidAddress when data.tokenAddress != permitted token", async () => {
			const uuid = uuidToBytes16("44444444-4444-4444-4444-444444444444");
			const value = U(50);
			const { fees, permitData } = await makePermit(uuid, value, 0n, {});
			const data = { ...buildData(uuid, value), tokenAddress: merchant.address }; // wrong token
			await expect(system.processTokenPayment(
				data, fees, 0n, permitData, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "InvalidAddress");
		});
	});

	describe("gas guard", () => {
		it("reverts GasClaimExceedsActual when gasAmount is far above actual gas", async () => {
			const uuid = uuidToBytes16("55555555-5555-5555-5555-555555555555");
			const service = U(100), gasAmount = U(90), value = service + gasAmount;
			const { fees, permitData } = await makePermit(uuid, value, gasAmount, { platformFeeBps: 500 });
			await expect(system.processTokenPayment(
				buildData(uuid, value), fees, gasAmount, permitData, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "GasClaimExceedsActual");
		});

		it("reverts when gasAmount >= value (InsufficientAllowance)", async () => {
			const uuid = uuidToBytes16("66666666-6666-6666-6666-666666666666");
			const value = U(10);
			const { fees, permitData } = await makePermit(uuid, value, value, {});
			await expect(system.processTokenPayment(
				buildData(uuid, value), fees, value, permitData, getTokenPrice(), tx,
			)).to.be.reverted;
		});
	});

	describe("SignatureTransfer semantics", () => {
		it("rejects replay of a used nonce (single-use)", async () => {
			const uuid = uuidToBytes16("77777777-7777-7777-7777-777777777777");
			const value = U(20);
			const { fees, permitData } = await makePermit(uuid, value, 0n, {});
			await system.processTokenPayment(buildData(uuid, value), fees, 0n, permitData, getTokenPrice(), tx);
			await expect(system.processTokenPayment(
				buildData(uuid, value), fees, 0n, permitData, getTokenPrice(), tx,
			)).to.be.reverted;
		});

		it("reverts when the permit deadline has passed", async () => {
			const uuid = uuidToBytes16("88888888-8888-8888-8888-888888888888");
			const value = U(10);
			const { fees, permitData } = await makePermit(uuid, value, 0n, {}, { deadlineOffset: -ONE_HOUR });
			await expect(system.processTokenPayment(
				buildData(uuid, value), fees, 0n, permitData, getTokenPrice(), tx,
			)).to.be.reverted;
		});

		it("reverts when called by non-owner", async () => {
			const uuid = uuidToBytes16("99999999-9999-9999-9999-999999999999");
			const value = U(10);
			const { fees, permitData } = await makePermit(uuid, value, 0n, {});
			await expect(system.connect(user).processTokenPayment(
				buildData(uuid, value), fees, 0n, permitData, getTokenPrice(), tx,
			)).to.be.revertedWithCustomError(system, "InvalidSigner");
		});
	});
});
