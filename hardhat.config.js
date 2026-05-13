require("@nomicfoundation/hardhat-toolbox");
require("dotenv/config");

function getAccounts() {
  const raw = (process.env.PRIVATE_KEY || "").replace(/^0x/, "");
  if (/^[0-9a-fA-F]{64}$/.test(raw)) return [`0x${raw}`];
  return [];
}

module.exports = {
  paths: { sources: "./contracts" },
  solidity: {
    compilers: [
      {
        version: "0.8.20",
        settings: {
          optimizer: { enabled: true, runs: 200 },
          viaIR: true
        }
      },
      {
        version: "0.8.19",
        settings: { optimizer: { enabled: true, runs: 200 } }
      }
    ]
  },
  networks: {
    arbitrumOne: {
      url: process.env.ARBITRUM_RPC_URL || "https://arb1.arbitrum.io/rpc",
      chainId: 42161,
      accounts: getAccounts()
    }
  },
  etherscan: {
    apiKey: { arbitrumOne: process.env.ARBISCAN_API_KEY || "" }
  }
};
