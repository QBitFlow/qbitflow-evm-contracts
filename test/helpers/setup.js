const { ethers } = require("hardhat");
const { TOKEN_DECIMALS } = require("./constants");
const { PERMIT2_ADDRESS } = require("./sigs");

// Idempotent: deploys MockPermit2, copies its runtime code to the canonical
// Permit2 address via hardhat_setCode. Call this in `before` (once per test file).
async function ensureMockPermit2() {
	const existingCode = await ethers.provider.getCode(PERMIT2_ADDRESS);
	if (existingCode && existingCode !== "0x") return; // already injected this run

	const MockPermit2 = await ethers.getContractFactory("MockPermit2");
	const instance = await MockPermit2.deploy();
	await instance.waitForDeployment();
	const runtimeCode = await ethers.provider.getCode(await instance.getAddress());
	await ethers.provider.send("hardhat_setCode", [PERMIT2_ADDRESS, runtimeCode]);
}

async function deploySystem(cosigner) {
	await ensureMockPermit2();
	const System = await ethers.getContractFactory("QBitFlowPaymentSystem");
	const system = await System.deploy(cosigner.address);
	await system.waitForDeployment();
	return system;
}

async function deployTokenPermit(name = "PermitToken", symbol = "PRM", decimals = TOKEN_DECIMALS) {
	const Token = await ethers.getContractFactory("MockERC20Permit");
	const token = await Token.deploy(name, symbol, decimals);
	await token.waitForDeployment();
	return token;
}

async function deployTokenNoPermit(name = "NoPermit", symbol = "NOP", decimals = TOKEN_DECIMALS) {
	const Token = await ethers.getContractFactory("MockERC20NoPermit");
	const token = await Token.deploy(name, symbol, decimals);
	await token.waitForDeployment();
	return token;
}

// EIP-3009 token (USDC/EURC-style) for the conventional x402 one-shot path.
async function deployTokenEip3009(name = "USD Coin", symbol = "USDC", decimals = TOKEN_DECIMALS) {
	const Token = await ethers.getContractFactory("MockERC3009");
	const token = await Token.deploy(name, symbol, decimals);
	await token.waitForDeployment();
	return token;
}

/// Predict the per-sub proxy address from the factory by uuid. Backend uses this
/// off-chain to know the spender address before the user signs the Permit2 PermitSingle.
async function predictProxyForUuid(system, uuid) {
	const factoryAddress = await system.factory();
	const factory = await ethers.getContractAt("QBitFlowProxyFactory", factoryAddress);
	return factory.predictProxy(uuid);
}

module.exports = {
	deploySystem,
	deployTokenPermit,
	deployTokenNoPermit,
	deployTokenEip3009,
	predictProxyForUuid,
	ensureMockPermit2,
};
