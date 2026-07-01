const { ethers } = require("hardhat");
const { expect } = require("chai");
const { deploySystem, ensureMockPermit2 } = require("./helpers/setup");
const { signUpdateOwner, signUpdateCosigner, ZERO_SIG } = require("./helpers/sigs");

describe("QBitFlowPaymentSystem - Owner & Cosigner rotation", function () {
	let system, owner, cosigner, newOwner, newCosigner, attacker;

	before(async () => { await ensureMockPermit2(); });

	beforeEach(async () => {
		[owner, cosigner, newOwner, newCosigner, attacker] = await ethers.getSigners();
		system = await deploySystem(cosigner);
	});

	describe("updateOwner", () => {
		it("rotates the owner with a valid cosigner signature + nonce", async () => {
			expect(await system.ownerAddress()).to.eq(owner.address);
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: newOwner.address, nonce });
			await expect(
				system.updateOwner(newOwner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.not.be.reverted;
			expect(await system.ownerAddress()).to.eq(newOwner.address);
		});

		it("reverts with an invalid cosigner signature", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			await expect(
				system.updateOwner(newOwner.address, nonce, ZERO_SIG),
			).to.be.reverted; // ECDSAInvalidSignature or similar
		});

		it("reverts with a signature from the wrong cosigner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const badSig = await signUpdateOwner(system, attacker, { newOwner: newOwner.address, nonce });
			await expect(
				system.updateOwner(newOwner.address, nonce, { v: badSig.v, r: badSig.r, s: badSig.s }),
			).to.be.revertedWithCustomError(system, "InvalidSignature");
		});

		it("rejects replay of a previously-used signature (nonce consumed)", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: newOwner.address, nonce });
			await system.updateOwner(newOwner.address, nonce, { v: sig.v, r: sig.r, s: sig.s });

			await expect(
				system.connect(newOwner).updateOwner(owner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidNonce");
		});

		it("rejects zero address as new owner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: ethers.ZeroAddress, nonce });
			await expect(
				system.updateOwner(ethers.ZeroAddress, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("rejects current owner as new owner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: owner.address, nonce });
			await expect(
				system.updateOwner(owner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("rejects cosigner as new owner (would collapse two-of-two trust)", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: cosigner.address, nonce });
			await expect(
				system.updateOwner(cosigner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("rejects callers other than the current owner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: newOwner.address, nonce });
			await expect(
				system.connect(attacker).updateOwner(newOwner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidSigner");
		});

		it("after rotation, new owner can act and old owner cannot", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateOwner(system, cosigner, { newOwner: newOwner.address, nonce });
			await system.updateOwner(newOwner.address, nonce, { v: sig.v, r: sig.r, s: sig.s });

			expect(await system.ownerAddress()).to.eq(newOwner.address);

			// v2: use forceCancelSubscription as an onlyOwner-gated function. The body short-
			// circuits on a non-active subscription, so passing any uuid produces a no-op
			// success for the new owner and reverts with InvalidSigner for the old.
			const dummyUuid = "0x11111111111111111111111111111111";
			await expect(system.connect(newOwner).forceCancelSubscription(dummyUuid)).to.not.be.reverted;
			await expect(system.connect(owner).forceCancelSubscription(dummyUuid)).to.be.revertedWithCustomError(system, "InvalidSigner");
		});
	});

	describe("updateCosigner", () => {
		it("rotates the cosigner with a valid current-cosigner signature + nonce", async () => {
			expect(await system.cosignerAddress()).to.eq(cosigner.address);
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateCosigner(system, cosigner, { newCosigner: newCosigner.address, nonce });
			await expect(
				system.updateCosigner(newCosigner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.not.be.reverted;
			expect(await system.cosignerAddress()).to.eq(newCosigner.address);
		});

		it("after rotation, new cosigner can sign updateOwner", async () => {
			let nonce = await system.nonceOf(cosigner.address);
			const rotateSig = await signUpdateCosigner(system, cosigner, { newCosigner: newCosigner.address, nonce });
			await system.updateCosigner(newCosigner.address, nonce, { v: rotateSig.v, r: rotateSig.r, s: rotateSig.s });

			nonce = await system.nonceOf(newCosigner.address);
			const oldCosignerSig = await signUpdateOwner(system, cosigner, { newOwner: newOwner.address, nonce });
			await expect(
				system.updateOwner(newOwner.address, nonce, { v: oldCosignerSig.v, r: oldCosignerSig.r, s: oldCosignerSig.s }),
			).to.be.revertedWithCustomError(system, "InvalidSignature");

			const newCosignerSig = await signUpdateOwner(system, newCosigner, { newOwner: newOwner.address, nonce });
			await expect(
				system.updateOwner(newOwner.address, nonce, { v: newCosignerSig.v, r: newCosignerSig.r, s: newCosignerSig.s }),
			).to.not.be.reverted;
			expect(await system.ownerAddress()).to.eq(newOwner.address);
		});

		it("rejects when caller is not the owner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateCosigner(system, cosigner, { newCosigner: newCosigner.address, nonce });
			await expect(
				system.connect(attacker).updateCosigner(newCosigner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidSigner");
		});

		it("rejects calls with a stale nonce after rotation", async () => {
			const nonce0 = await system.nonceOf(cosigner.address);
			const sig0 = await signUpdateCosigner(system, cosigner, { newCosigner: newCosigner.address, nonce: nonce0 });
			await system.updateCosigner(newCosigner.address, nonce0, { v: sig0.v, r: sig0.r, s: sig0.s });

			const sig1 = await signUpdateCosigner(system, newCosigner, { newCosigner: attacker.address, nonce: 999 });
			await expect(
				system.updateCosigner(attacker.address, 999, { v: sig1.v, r: sig1.r, s: sig1.s }),
			).to.be.revertedWithCustomError(system, "InvalidNonce");
		});

		it("rejects setting cosigner == owner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateCosigner(system, cosigner, { newCosigner: owner.address, nonce });
			await expect(
				system.updateCosigner(owner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("rejects setting cosigner == zero", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateCosigner(system, cosigner, { newCosigner: ethers.ZeroAddress, nonce });
			await expect(
				system.updateCosigner(ethers.ZeroAddress, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});

		it("rejects setting cosigner == current cosigner", async () => {
			const nonce = await system.nonceOf(cosigner.address);
			const sig = await signUpdateCosigner(system, cosigner, { newCosigner: cosigner.address, nonce });
			await expect(
				system.updateCosigner(cosigner.address, nonce, { v: sig.v, r: sig.r, s: sig.s }),
			).to.be.revertedWithCustomError(system, "InvalidAddress");
		});
	});
});
