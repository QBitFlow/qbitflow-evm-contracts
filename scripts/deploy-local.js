const path = require("path");
const fs = require("fs");

const PERMIT2_ADDRESS = "0x000000000022D473030F116dDEE9F6B43aC78BA3";

const deploy = async (hre, name, signer, contractArgs) => {
	console.log(`\nDeploying ${name} contract...`);
	const contractFactory = await hre.ethers.getContractFactory(name, {
		signer: signer,
	});
	const contract = await contractFactory.deploy(...contractArgs);
	await contract.waitForDeployment();
	console.log(`${name} deployed to:`, await contract.getAddress());
	return contract;
};


const TEST_USERS = [
	"0x8626f6940E2eb28930eFb4CeF49B2d1F2C9C1199",
	"0x1CBd3b2770909D4e10f157cABC84C7264073C9Ec",

	"0x2546BcD3c84621e976D8185a91A922aE77ECEc30",
	"0xcd3B766CCDd6AE721141F452C550Ca635964ce71",
	"0xdF3e18d64BC6A983f673Ab319CCaE4f1a57C7097"

]

const mintTo = async (hre, token, address, decimals) => {
	await token.mint(address, hre.ethers.parseUnits("1000000", decimals)); // 1000000 tokens with specified decimals

	// Get the token balance of the user
	const userBalance = await token.balanceOf(address);
	console.log(
		`User ${address} token balance: ${hre.ethers.formatUnits(
			userBalance,
			decimals,
		)} tokens`,
	);
}

// This is only for testing purposes, to deploy a mock USDC token
// In production, you would use a real USDC token contract or a similar ERC20 token
async function deployTokens(hre, deployer) {
	console.log("\nDeploying mock tokens...");

	const usdc = await deploy(hre, "USDC", deployer, []);

	// Deploy WETH token
	const weth = await deploy(hre, "WETH", deployer, []);

	return [
		{
			name: "USDC",
			address: await usdc.getAddress(),
			decimals: 6,
			contract: usdc,
		},
		{
			name: "WETH",
			address: await weth.getAddress(),
			decimals: 18,
			contract: weth,
		},
	];
}

async function main() {
	// Deploy QBitFlowPaymentSystem and QBitFlowSubscriptionHandler contracts

	// Program takes an environment file as parameter. Ensure it's a valid one, then load the environment variables
	if (process.argv.length !== 4) {
		throw new Error(
			"Please provide the path to the .env file as an argument",
		);
	}

	const envFilePath = process.argv[2];
	if (!/^\.env(\..+)?$/.test(path.basename(envFilePath))) {
		throw new Error(
			"Please provide a valid environment file (.env, .env.test, .env.production, etc.)",
		);
	}
	// Ensure the file exists
	if (!fs.existsSync(envFilePath)) {
		throw new Error(`The file ${envFilePath} does not exist`);
	}

	// Load environment variables from the provided file
	require("dotenv").config({ path: envFilePath });

	const hre = require("hardhat");

	const cosignerAddress = process.argv[3];
	if (!hre.ethers.isAddress(cosignerAddress)) {
		throw new Error("Please provide a valid cosigner address");
	}

	// Create deployer account from private key
	const privateKey = process.env.ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY;
	if (!privateKey) {
		throw new Error(
			"Please set your ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY in .env file",
		);
	}

	console.log("Hardhat network:", hre.network.name);

	const deployer = new hre.ethers.Wallet(privateKey, hre.ethers.provider);
	if (!deployer) {
		throw new Error(
			"Failed to create deployer wallet. Please check your private key.",
		);
	}

	// Check if the deployer wallet is connected to the provider
	const deployerBalance = await hre.ethers.provider.getBalance(
		deployer.address,
	);

	console.log("Deploying contracts with account:", deployer.address);
	console.log("Deployer balance:", deployerBalance);

	if (deployerBalance == 0) {
		throw new Error(
			"Deployer wallet has no balance. Please fund the wallet before deploying.",
		);
	}

	const coreSystem = await deploy(hre, "QBitFlowPaymentSystem", deployer, [
		cosignerAddress,
	]);

	const deployerBalanceAfterDeployment = await hre.ethers.provider.getBalance(
		deployer.address,
	);
	console.log(
		"Deployer balance after deployment:",
		deployerBalanceAfterDeployment,
		"Deployment cost:",
		deployerBalance - deployerBalanceAfterDeployment,
	);

	// Deploy mock tokens
	const tokens = await deployTokens(hre, deployer);


	// Save the contract addresses for later use
	const addresses = {
		QBitFlowPaymentSystem: await coreSystem.getAddress(),
		// QBitFlowSubscriptionHandler: await subscriptionHandler.getAddress(),
		...tokens.map((token) => ({
			[token.name]: {
				address: token.address,
				decimals: token.decimals,
			},
		})),
	};

	// Write addresses to a file
	fs.writeFileSync(
		path.join(__dirname, "../deployed-addresses.json"),
		JSON.stringify(addresses, null, 2),
	);

	// Mint tokens to test users
	for (const user of TEST_USERS) {
		for (const token of tokens) {
			await mintTo(hre, token.contract, user, token.decimals);
		}
	}

	// Deploy Mock Permit2 to the Permit2 address if not already deployed
	const existingCode = await hre.ethers.provider.getCode(PERMIT2_ADDRESS);
	if (existingCode && existingCode !== "0x") console.log("MockPermit2 already deployed at Permit2 address");
	else {
		console.log("Deploying MockPermit2 to Permit2 address...");
		const MockPermit2 = await hre.ethers.getContractFactory("MockPermit2");
		const instance = await MockPermit2.deploy();
		await instance.waitForDeployment();
		const runtimeCode = await hre.ethers.provider.getCode(await instance.getAddress());
		await hre.ethers.provider.send("hardhat_setCode", [PERMIT2_ADDRESS, runtimeCode]);
	}


	// Deploy mock ERC3009
	// console.log("Deploying MockERC3009 to ERC3009 address...");
	// const MockERC3009 = await hre.ethers.getContractFactory("MockERC3009");
	// const instance = await MockERC3009.deploy();
	// await instance.waitForDeployment();
	// const runtimeCode = await hre.ethers.provider.getCode(await instance.getAddress());
	// await hre.ethers.provider.send("hardhat_setCode", [ERC3009_ADDRESS, runtimeCode]);
}

main()
	.then(() => process.exit(0))
	.catch((error) => {
		console.error(error);
		process.exit(1);
	});
