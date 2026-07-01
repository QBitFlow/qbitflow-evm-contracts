const { ethers } = require("hardhat");
const { tokenPriceInWei } = require("./constants");

// v2: tokenPriceInWei is a top-level arg passed alongside every gas-refund-wrapped
// call (createSubscription, executeSubscription, settleX402Batch, etc.). Tests get
// the canonical value via this helper. Returns a BigInt.
const getTokenPrice = () => BigInt(tokenPriceInWei);

// v2 Fee struct. Pass-through with sensible defaults so specs that don't care about
// org / referrer fees can write `buildFees({ platformFeeBps: 200 })`.
function buildFees({
	platformFeeBps = 0,
	organization = ethers.ZeroAddress,
	organizationFeeBps = 0,
	referrer = ethers.ZeroAddress,
	referrerBps = 0,
	referrerDeadline = 0,
} = {}) {
	return {
		platformFeeBps,
		organizationFee: { organization, feeBps: organizationFeeBps },
		referrerFee: { referrer, feeBps: referrerBps, deadline: referrerDeadline },
	};
}

module.exports = {
	getTokenPrice,
	buildFees,
};
