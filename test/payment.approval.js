// v2: one-time payments via Permit2 with a NON-permit token. User approves Permit2
// once (gas-paying setup); subsequent one-time payments are gasless via Permit2
// PermitSingle. Native-ETH path: owner-signed (binds value + deadline + fee config).

const { ethers } = require("hardhat");
const { expect } = require("chai");
const { uuidToBytes16 } = require("./helpers/uuid");
const { getTokenPrice, buildFees } = require("./helpers/helpers");
const { deploySystem, deployTokenNoPermit, ensureMockPermit2 } = require("./helpers/setup");
const { setupPermit2Approval } = require("./helpers/permit");
const { EMPTY_REFERRER, buildPermit2WitnessData, signProcessPayment } = require("./helpers/sigs");

const ONE_YEAR = 365 * 86400;
const ZA = ethers.ZeroAddress;
// Deterministic gas price so the anti-inflation guard's effective-gas basis is stable.
const GP = ethers.parseUnits("10", "gwei");
const txGp = { gasPrice: GP };

describe("One-time payments — non-permit token (Permit2) + native ETH", () => {
	let owner, user, merchant, organization, cosigner;
	let token, system;
	let tokenAddress;
	let provider;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, user, merchant, organization, cosigner] = await ethers.getSigners();
		provider = ethers.provider;
		token = await deployTokenNoPermit("NoPermit", "NOP", 18);
		tokenAddress = await token.getAddress();
		system = await deploySystem(cosigner);

		await token.mint(user.address, ethers.parseEther("1000"));
		await setupPermit2Approval(token, user);
	});

	const buildData = (amount, uuid = null) => ({
		uuid: uuid || uuidToBytes16("01890f2f-3c8b-7a60-a2e2-9b1d3f5d7c6b"),
		from: user.address,
		to: merchant.address,
		tokenAddress,
		amount,
	});

	// Witness-bound Permit2 data for the trustless one-time token payment. gasAmount = 0 here, so
	// the signed amount IS the service amount and the split is over the full amount (these tests
	// don't exercise the gas slice — see payment.permit.spec.js for that).
	const makePermit = async (uuid, amount, feeArgs = {}) => {
		const { timestamp } = await provider.getBlock("latest");
		return buildPermit2WitnessData(user, {
			token: tokenAddress,
			amount,
			nonce: ethers.toBigInt(ethers.randomBytes(32)),
			deadline: timestamp + ONE_YEAR,
			spender: await system.getAddress(),
			witness: {
				to: merchant.address,
				gasAmount: 0n,
				platformFeeBps: feeArgs.platformFeeBps ?? 0,
				organization: feeArgs.organization ?? ZA,
				organizationFeeBps: feeArgs.organizationFeeBps ?? 0,
				referrer: ZA,
				referrerBps: 0,
				referrerDeadline: 0,
				uuid,
			},
		});
	};

	describe("processTokenPayment (Permit2 witness path, non-permit token)", () => {
		it("transfers correctly with min fee enforced", async () => {
			const uuid = uuidToBytes16("01890f2f-3c8b-7a60-a2e2-9b1d3f5d7c6b");
			const amount = ethers.parseEther("100");
			const permitData = await makePermit(uuid, amount);
			const data = buildData(amount, uuid);
			const fees = buildFees();

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOwner = await token.balanceOf(owner.address);

			await system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp);

			const minFee = (amount * 50n) / 10000n;
			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + amount - minFee);
			// gasAmount = 0, so the owner receives exactly the platform fee (no separate gas refund).
			expect(await token.balanceOf(owner.address)).to.eq(beforeOwner + minFee);
		});

		it("transfers correctly with platform fee + organization fee", async () => {
			const uuid = uuidToBytes16("22222222-1111-2222-3333-444444444444");
			const amount = ethers.parseEther("100");
			const feeArgs = {
				platformFeeBps: 300,
				organization: organization.address,
				organizationFeeBps: 250,
			};
			const permitData = await makePermit(uuid, amount, feeArgs);
			const data = buildData(amount, uuid);
			const fees = buildFees(feeArgs);

			const beforeMerchant = await token.balanceOf(merchant.address);
			const beforeOrg = await token.balanceOf(organization.address);

			await system.processTokenPayment(data, fees, 0n, permitData, getTokenPrice(), txGp);

			const ownerCut = (amount * 300n) / 10000n;
			const orgCut = ((amount - ownerCut) * 250n) / 10000n;
			const merchantCut = amount - ownerCut - orgCut;

			expect(await token.balanceOf(merchant.address)).to.eq(beforeMerchant + merchantCut);
			expect(await token.balanceOf(organization.address)).to.eq(beforeOrg + orgCut);
		});

		it("reverts if data.to is zero", async () => {
			const uuid = uuidToBytes16("33333333-1111-2222-3333-444444444444");
			const amount = ethers.parseEther("10");
			const permitData = await makePermit(uuid, amount);
			const data = { ...buildData(amount, uuid), to: ZA };
			await expect(
				system.processTokenPayment(data, buildFees(), 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("reverts if data.to == data.from", async () => {
			const uuid = uuidToBytes16("44444444-1111-2222-3333-444444444444");
			const amount = ethers.parseEther("10");
			const permitData = await makePermit(uuid, amount);
			const data = { ...buildData(amount, uuid), to: user.address };
			await expect(
				system.processTokenPayment(data, buildFees(), 0n, permitData, getTokenPrice(), txGp),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});
	});

	describe("processPayment (native ETH)", () => {
		it("splits native value between merchant, owner (fee) and organization", async () => {
			const amount = ethers.parseEther("1");
			const feeBps = 200;
			const orgFeeBps = 100;
			const uuid = uuidToBytes16("99999999-9999-9999-9999-999999999999");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 3600;

			const fees = buildFees({
				platformFeeBps: feeBps,
				organization: organization.address,
				organizationFeeBps: orgFeeBps,
			});
			const ownerSig = await signProcessPayment(system, owner, {
				merchant: merchant.address,
				uuid,
				value: amount,
				deadline,
				platformFeeBps: feeBps,
				organization: organization.address,
				organizationFeeBps: orgFeeBps,
			});

			const beforeMerchant = await provider.getBalance(merchant.address);
			const beforeOwner = await provider.getBalance(owner.address);
			const beforeOrg = await provider.getBalance(organization.address);

			await system.connect(user).processPayment(
				merchant.address, uuid, fees, deadline,
				{ v: ownerSig.v, r: ownerSig.r, s: ownerSig.s },
				{ value: amount },
			);

			const ownerCut = (amount * BigInt(feeBps)) / 10000n;
			const orgCut = ((amount - ownerCut) * BigInt(orgFeeBps)) / 10000n;
			const merchantCut = amount - ownerCut - orgCut;

			expect(await provider.getBalance(merchant.address)).to.eq(beforeMerchant + merchantCut);
			expect(await provider.getBalance(owner.address)).to.eq(beforeOwner + ownerCut);
			expect(await provider.getBalance(organization.address)).to.eq(beforeOrg + orgCut);
		});

		it("reverts when merchant is zero", async () => {
			const uuid = uuidToBytes16("aaaa1234-aaaa-aaaa-aaaa-aaaaaaaaaaaa");
			const amount = ethers.parseEther("0.1");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 3600;
			const fees = buildFees({ platformFeeBps: 200 });
			const ownerSig = await signProcessPayment(system, owner, {
				merchant: ZA, uuid, value: amount, deadline, platformFeeBps: 200,
			});

			await expect(
				system.connect(user).processPayment(
					ZA, uuid, fees, deadline,
					{ v: ownerSig.v, r: ownerSig.r, s: ownerSig.s },
					{ value: amount },
				),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("reverts when merchant equals sender", async () => {
			const uuid = uuidToBytes16("bbbb1234-bbbb-bbbb-bbbb-bbbbbbbbbbbb");
			const amount = ethers.parseEther("0.1");
			const now = (await provider.getBlock("latest")).timestamp;
			const deadline = now + 3600;
			const fees = buildFees({ platformFeeBps: 200 });
			const ownerSig = await signProcessPayment(system, owner, {
				merchant: user.address, uuid, value: amount, deadline, platformFeeBps: 200,
			});

			await expect(
				system.connect(user).processPayment(
					user.address, uuid, fees, deadline,
					{ v: ownerSig.v, r: ownerSig.r, s: ownerSig.s },
					{ value: amount },
				),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});
	});
});
