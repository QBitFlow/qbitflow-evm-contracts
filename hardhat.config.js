require("@nomicfoundation/hardhat-toolbox");
require("dotenv").config({path: process.env.DOTENV_PATH || ".env"});
require("hardhat-contract-sizer");

module.exports = {
	solidity: {
		version: "0.8.35",
		settings: {
			optimizer: {
				enabled: true,
				runs: 200,
			},
			viaIR: true,
			evmVersion: "cancun",
		},
		contractSizer: {
			alphaSort: true,
			disambiguatePaths: false,
			runOnCompile: true,      // auto-print sizes after every compile
			strict: true,            // fail build if > 24,576 bytes
			only: [],                // e.g. [":ERC20$"] to filter
      },
	},
	networks: {
		hardhat: {
			chainId: 1337,
			mining: {
				// Tests require immediate receipts (chai-matchers `.to.emit` and
				// `.revertedWithCustomError` race the receipt fetch on interval mining
				// and fail with "receipt should not be null"). For local-node debugging
				// use the `localhost` network entry below, which keeps interval mining.
				auto: true,
			},
		},
		sepolia: {
			url: process.env.ETHEREUM_NETWORK_URL_TEST,
			accounts: process.env
				.ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY_TEST
				? [process.env.ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY_TEST]
				: [],
		},
		mainnet: {
			url: process.env.ETHEREUM_NETWORK_URL,
			accounts: process.env.ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY
				? [process.env.ETHEREUM_CONTRACT_OWNER_WALLET_PRIVATE_KEY]
				: [],
		},
		localhost: {
			url: "http://127.0.0.1:8545",
			chainId: 1337,
			mining: {
				auto: false, // disable automine
				interval: 1000, // mine every 1000 ms (1s)
			},
		},
	},
	// etherscan: {
	// 	apiKey: process.env.ETHEREUM_ETHERSCAN_API_KEY, // optional for verification
	// },
	paths: {
		sources: "./contracts",
		tests: "./test",
		cache: "./cache",
		artifacts: "./artifacts",
	},
};
