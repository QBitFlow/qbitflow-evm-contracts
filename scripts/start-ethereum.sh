 #!/bin/sh
set -e

# Start hardhat node in background
npx hardhat node &
HARDHAT_PID=$!

# Wait for node to be ready
echo "Waiting for Hardhat node..."
until curl -sf http://localhost:8545 -X POST -H "Content-Type: application/json" --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' > /dev/null 2>&1; do
	sleep 1
done
echo "Hardhat node is ready"

# Deploy contracts
npm run deploy-test 0x70997970C51812dc3A010C7d01b50e0d17dc79C8

echo "Ethereum contracts deployed successfully"

# Keep container running
wait $HARDHAT_PID