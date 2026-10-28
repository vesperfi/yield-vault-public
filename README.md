# Yield Vault

ERC-4626 yield-bearing vaults built on OpenZeppelin upgradeable contracts (UUPS). Users deposit an asset and receive shares; the vault lends idle funds to one or more `IStrategy` implementations, which report profit, loss and payback back to the vault via `reportEarning`.

## Vault Types

- **`YieldVault`** — base ERC-4626 vault with multi-strategy allocation by debt ratio, a withdraw queue, performance fee (capped at 20%), and pause/shutdown switches. Use this for permissionless deposits/withdrawals.
- **`WhitelistedYieldVault`** — same as `YieldVault` but restricts `deposit` / `mint` to a whitelisted caller and `withdraw` / `redeem` to a whitelisted share owner. The whitelist is managed by maintainers. Use this for KYC'd or institutional deployments.
- **`YieldVaultFactory`** — deploys ERC-1967 proxies for either vault type against owner-controlled implementations. It checks each implementation's `vaultType()` when it is set, so the two implementations can't be swapped.

## Roles

| Role       | Can                                                                                                            |
| ---------- | -------------------------------------------------------------------------------------------------------------- |
| Owner      | Add/remove strategies, update performance fee, minimum deposit, vault rewards, sweep non-asset tokens, upgrade |
| Maintainer | Update debt ratios and withdraw queue, manage the whitelist (`WhitelistedYieldVault`)                          |
| Keeper     | Pause/unpause, shutdown/restart, add/remove keepers and maintainers                                            |

The owner also passes every keeper and maintainer check.

## Requirements

- [Foundry](https://book.getfoundry.sh/getting-started/installation)
- Node.js + npm (for Hardhat deployment scripts)

## Setup

```bash
forge install
npm install
```

## Test

```bash
forge test
```

## Coverage

```bash
forge coverage
```

For an HTML report (requires [lcov](https://formulae.brew.sh/formula/lcov)):

```bash
forge coverage --report lcov && genhtml lcov.info --branch --output-dir coverage --rc derive_function_end_line=0
```

Open `coverage/index.html` in a browser.

## Deploy

Deployments use `hardhat-deploy`. Set the RPC URL for the target network (`ETHEREUM_NODE_URL`, `HEMI_NODE_URL`), the deployer (`DEPLOYER` and `PRIVATE_KEY` or `MNEMONIC`) and `ETHERSCAN_API_KEY` in `.env`, then:

```bash
npm run deploy:ethereum                     # deploys implementations and factory
npm run create-vaults:ethereum              # creates YieldVault proxies from deploy-config
npm run create-whitelisted-vaults:ethereum  # creates WhitelistedYieldVault proxies from deploy-config
npm run release:ethereum                    # snapshots deployed addresses to releases/
```

Swap `:ethereum` for `:hemi` (or add a network in [hardhat.config.ts](hardhat.config.ts)) to target a different chain. Per-network vault parameters live in [deploy-config/](deploy-config/). Vault creation skips any vault whose symbol and asset already appear in `releases/`; set `ALLOW_DUPLICATE_VAULT=1` to override.

To verify the factory-created vault proxies on the explorer:

```bash
npx hardhat verify-vaults --network ethereum
```

## Audits

- [Quantstamp](docs/audits/hemi-yield-vault-final-report.pdf), November 2025, covering `YieldVault` and `YieldVaultFactory` (up to commit `f6685d2`).
