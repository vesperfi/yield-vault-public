# YieldVault: Technical Overview

**Repo:** [bloqpriv/yield-vault](https://github.com/bloqpriv/yield-vault) · **Source version:** `1.3.0` · **Solidity** `0.8.30` · OpenZeppelin Upgradeable v5 · UUPS proxies
**Start here:** [system overview](overview.md) · **Companion:** [Vesper Strategies technical overview](https://github.com/bloqpriv/vesper-strategies/blob/main/docs/vesper-strategies.md)

## 1. What it is

`YieldVault` is an upgradeable ERC-4626 vault. Users deposit one asset (USDC, USDT, WETH, WBTC, cbBTC, hemiBTC, frxUSD) and receive 18-decimal shares. The vault earns nothing by itself. It **lends** idle assets to registered **strategies**, which deploy them into external protocols and report profit or loss back.

| Contract                          | Role                                                                                                               |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------ |
| `src/YieldVault.sol`              | Core vault: ERC-4626 + Permit + Ownable2Step + pause/shutdown + UUPS                                               |
| `src/WhitelistedYieldVault.sol`   | Same, but deposit/mint need a whitelisted `msg.sender` and withdraw/redeem a whitelisted share `owner_`            |
| `src/ShutdownableUpgradeable.sol` | Adds a `shutdown` state on top of OZ `Pausable`                                                                    |
| `src/YieldVaultFactory.sol`       | Non-upgradeable, owner-only factory deploying ERC-1967 proxies; checks `vaultType()` when an implementation is set |

**Live vs source.** This document describes source `1.3.0`. Deployed vaults report `version()` `1.0.0` until upgraded, and 1.0.0 differs:

- no `maxDebt`: the strategy limit is the debt-ratio share alone;
- no severe-loss pause;
- the `InsufficientBalance` check is gross (`profit + payback`, no credit netting);
- fee shares are `convertToShares(fee)` at the pre-profit price, so they are worth more than `fee`;
- the performance-fee cap is 100%, not 20%;
- the owner is added to the keeper and maintainer sets at initialization;
- a deposit that mints 0 shares does not revert, and the `max*` views are not zeroed when paused, shut down or not whitelisted;
- the deployed factory does not check `vaultType()`.

Always check `version()` and the ERC-1967 implementation slot on-chain.

## 2. Accounting model

```
totalAssets = idle asset balance + Σ strategy.totalDebt   (book value)
```

- **Book-value share price.** Strategy yield enters the price only when the strategy reports it, and losses likewise. Unreported losses are invisible, so users who exit before a report exit at the old price. Profit enters the price in one step at `reportEarning`, with no unlock period, so a deposit made just before a report shares in yield earned before it. Whitelisting limits who can do this; nothing in the vault prevents it.
- **Decimals offset** `= 18 − asset.decimals()` feeds OZ's virtual-share inflation protection (12 for USDC, 10 for WBTC, 0 for WETH and frxUSD). With offset 0, protection rests on the single virtual share plus the `ZeroShares` revert and `minimumDepositLimit`. Assets with more than 18 decimals revert.
- **Pull funding.** Deposits stay idle until a strategy draws its credit line during `reportEarning`.

Per-strategy state (`getStrategyConfig` returns it in this order): `active, totalDebt, totalLoss, totalProfit, debtRatio (BPS), maxDebt`.

`Σ debtRatio ≤ 10 000`. Whatever is left over stays idle as a withdrawal buffer. Credit line and excess debt are explained in §4.

## 3. User flows

|                       | Paused | Shut down | Other checks                                                 |
| --------------------- | ------ | --------- | ------------------------------------------------------------ |
| `deposit` / `mint`    | ✖      | ✖         | amount ≥ `minimumDepositLimit` (default 1)                   |
| `withdraw` / `redeem` | ✔      | ✖         | non-zero amount; pulls from strategies if idle is short (§5) |

`maxDeposit`/`maxMint` read 0 while paused or shut down, and `maxWithdraw`/`maxRedeem` read 0 while shut down. Otherwise `maxWithdraw`/`maxRedeem` are book value, not liquidity: an exit can still revert if idle plus the withdraw queue falls short. A deposit that would mint 0 shares reverts (`ZeroShares`).

**WhitelistedYieldVault.** Entry checks `msg.sender`, not `receiver`, and exit checks the share `owner_`. Share transfers are not gated, so a non-whitelisted address can hold shares but not redeem them, and removing an address from the whitelist freezes its exits (`maxWithdraw`/`maxRedeem` read 0 for it). `maxDeposit`/`maxMint` don't check the whitelist.

## 4. Rebalance: how strategies draw and return funds

The vault never pushes funds and never calls `rebalance`. Each strategy's keeper calls `strategy.rebalance()`. The strategy then:

1. Values its position (`tvl()`) against its book debt `vault.totalDebtOf(strategy)`. The difference is its `profit` or `loss`.
2. Reads `payback = vault.excessDebt(strategy)` and frees enough funds to cover `profit + payback`.
3. Calls `vault.reportEarning(profit, loss, payback)`. The vault settles: it pays out the strategy's **credit line**, or pulls profit and payback back.
4. Deposits whatever it holds afterwards into its protocol.

**Credit line vs excess debt.** Both are computed from the strategy limit `min(debtRatio × totalAssets / 10 000, maxDebt)`:

- **Credit line**: how much more the strategy may borrow now. It is `min(limit − debt, vaultLimit − vaultDebt, idle)`, where `vaultLimit = totalDebtRatio × totalAssets / 10 000`. It is never more than the vault's idle balance, and it is 0 when the vault is shut down.
- **Excess debt**: how much the strategy must return. It is `debt − limit` when positive, and the whole debt when the vault is shut down.

The two are mutually exclusive: if the strategy is below its limit it may draw, and if it is above it must repay. Both can be 0 when the vault-wide limit binds or the vault has no idle funds. Anything that changes the limit, such as `updateDebtRatio`, `updateMaxDebt`, deposits and withdrawals moving `totalAssets`, or shutdown, takes effect at the strategy's **next** rebalance.

**`reportEarning` order of operations** (`msg.sender` must be an active strategy):

1. Revert if `profit` and `loss` are both > 0.
2. **Fee:** `fee = profit × performanceFee / 10 000` (max 20%). Shares are minted to `strategy.feeCollector()` at the post-profit price, net of their own dilution (`fee × (supply + 10^offset) / (totalAssets + profit − fee + 1)`), so they redeem for `fee` (rounded down). Each report with `profit > 0` pays the fee. This includes profit that only recovers a loss that the strategy reported before: the vault does not subtract `totalLoss` from later profit. For example, with a 2% fee, a strategy with debt 800 000 reports a loss of 4 000 (debt 796 000), then reports a profit of 4 000. The vault charges a fee of 80, although the net return is 0.
3. **Loss:** debt −= loss (`LossTooHigh` if loss > debt). `debtRatio` is also cut by `loss × 10 000 / totalAssets` (post-loss `totalAssets`, capped at the current ratio), so a losing strategy is allocated less until a maintainer restores the ratio. If `maxDebt` was the binding limit before the loss, `maxDebt` is also cut by the part of the loss below the cap (emitting `UpdatedStrategyMaxDebt`), so the credit line does not hand the loss straight back. An uncapped or ratio-bound strategy keeps its `maxDebt`. A single loss of at least 10% of `totalAssets` also **pauses** the vault, so new deposits can't dilute holders' recovery, until a keeper unpauses. This applies to `reportLoss` too.
4. **Payback:** reporting profit while `payback < excessDebt` reverts (`IncorrectPayback`): no profit is booked until the debt is back in range. Debt −= `min(excessDebt, payback)`.
5. **Credit:** the credit line is computed after payback, on `totalAssets` before the reported profit arrives, and debt += credit line.
6. **Net transfer:** `owed = profit + min(excessDebt, payback)`. If `owed < credit` the vault **sends** `credit − owed`; otherwise it **pulls** `owed − credit` with `transferFrom`, so the strategy must have approved the vault. Before transferring, the vault checks that the strategy holds at least `profit + payback − credit` using the **reported** payback (`InsufficientBalance`), so over-reporting payback needs a balance that is never pulled.

The vault does not verify profit. Each strategy's `tvl()` is therefore part of the vault's trust base, as are its `withdraw` (§5) and the `vaultRewards` hook (§6). Outside a rebalance, a strategy can also call `reportLoss(loss)` or `repayDebt(amount)`.

**Worked example** (USDC, 10% fee). Start: idle 200 000; strategy A debt 500 000 (ratio 70%, raised from 60%); strategy B debt 300 000 (ratio 20%, already cut from 30%, so B starts 100 000 over its limit); `totalAssets` 1 000 000, so `vaultLimit` = 900 000.

| Event                                       | Computation                                                                         | Result                                                                                                                    |
| ------------------------------------------- | ----------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| A rebalances with `tvl` 510 000             | profit 10 000; excess 0; credit = min(700k − 500k, 900k − 800k, 200k) = **100 000** | Vault sends 100 000 − 10 000 = 90 000. A's debt is 600 000, idle 110 000, `totalAssets` 1 010 000. Fee shares worth 1 000 |
| Maintainer cuts B to 10%                    | B's limit = 101 000, so excess = **199 000**                                        | Nothing moves yet                                                                                                         |
| B reports profit 5 000 with payback 100 000 | payback < excess                                                                    | Reverts `IncorrectPayback`                                                                                                |
| B rebalances `(0, 0, 199 000)`              | credit 0 (B is at its new limit)                                                    | Vault pulls 199 000. B's debt is 101 000, idle 309 000                                                                    |

## 5. Withdraw queue

`withdrawQueue` is the ordered list of strategies the vault draws from when its idle balance cannot cover a `withdraw` or `redeem`.

- `addStrategy` appends to the end. `removeStrategy` drops the entry and keeps the order of the rest.
- A maintainer reorders it with `updateWithdrawQueue`, which must list every active strategy exactly once. In practice the most liquid and cheapest-to-exit strategies go first.

Algorithm for `shortfall = assets − idle`:

1. For each strategy in queue order, skip it if its debt is 0. Otherwise call `strategy.withdraw(min(remaining shortfall, strategy debt))` inside **try/catch**. A reverting strategy is skipped silently.
2. Credit the vault's **measured balance increase**, not the requested amount. Reduce that strategy's debt by `min(debt, received)`.
3. Stop once the total received covers the shortfall.
4. If it is still short, revert `AssetsCanNotBeWithdrawn(available)`. The user can retry with a smaller amount; there are no partial fills.

Example, from the state after A's rebalance and before B's ratio cut (idle 110 000; queue `[B, A]`): a user withdraws 250 000, so the shortfall is 140 000.

- B is asked for 140 000. If it delivers, B's debt drops to 160 000.
- If B delivers only 100 000, A is asked for the remaining 40 000.
- If B reverts, A is asked for the full 140 000.

Withdrawals lower `totalAssets`, which lowers every strategy's limit. Strategies may then show excess debt at their next rebalance. Funds pulled this way return to the strategies only through future credit lines, which are capped by idle funds. Keeping `Σ debtRatio < 10 000` leaves an idle buffer so most withdrawals never touch the queue.

**What an exit trusts.** Debt drops only by what arrives, so an undelivered amount, including exit slippage, stays booked as debt until that strategy's next report and is then shared by the remaining holders. The `try/catch` also swallows out-of-gas, so a low gas limit can make the vault skip a strategy. There is no reentrancy guard: `strategy.withdraw` and `vaultRewards.updateReward` run in the middle of an exit, before shares are burned.

## 6. Roles

| Role                     | Powers                                                                                                                                                                                                          |
| ------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Owner** (Ownable2Step) | `addStrategy`, `removeStrategy` (only when debt is 0), performance fee, min deposit, `vaultRewards`, `sweep` (never the asset), **raise** `maxDebt`, **UUPS upgrade**; passes every keeper and maintainer check |
| **Keeper**               | `pause`/`unpause`, `shutdown`/`restart`, add/remove keepers **and** maintainers, **lower** `maxDebt`                                                                                                            |
| **Maintainer**           | `updateDebtRatio`, `updateWithdrawQueue` (every active strategy exactly once), whitelist, **lower** `maxDebt`                                                                                                   |
| **Strategy**             | `reportEarning`, `reportLoss`, `repayDebt` for itself                                                                                                                                                           |

Keeper and maintainer sets start empty. The owner passes both checks and adds them. Keepers can appoint maintainers, so keeper power includes maintainer power.

**Allocation guardrails.** `addStrategy` sets `maxDebt = type(uint256).max` (uncapped), and a maintainer alone can raise any active strategy's `debtRatio` while `Σ debtRatio ≤ 10 000`. Lowering `maxDebt` is the only per-strategy ceiling that a maintainer cannot lift.

`governor()` returns `owner()` and `token()` returns `asset()`. These shims exist for Vesper strategies.

**`vaultRewards` hook.** When set, every mint, burn and transfer first calls `vaultRewards.updateReward` for the sender and the receiver. A reverting rewards contract therefore blocks deposits, withdrawals, transfers and fee minting (so any `reportEarning` whose fee rounds above 0). The owner can replace it but never unset it (`updateVaultRewards` rejects `address(0)`), so it is part of the vault's trust base.

**Shutdown** is an unwind mode. User exits freeze, credit goes to 0, and every strategy owes its whole debt on its next rebalance. A keeper then calls `restart` and users exit from the idle balance. `restart` brings credit lines back, so set debt ratios (or `maxDebt`) to 0 first, or the strategies draw the idle funds again at their next rebalance.
**Retiring a strategy:** set `debtRatio` (or `maxDebt`) to 0 → the strategy rebalances and repays → `removeStrategy`.

## 7. Upgradeability and storage

UUPS with owner-gated `_authorizeUpgrade`. All repo state uses ERC-7201 namespaces: `vault.storage.YieldVault` (`0xea9b…0500`), `vesper.storage.Shutdownable` (`0x019a…7100`) and `vault.storage.WhitelistedYieldVault` (`0x472c…6200`). Storage is append-only.
**Upgrading a 1.0.0 vault to 1.3.0:** existing strategies read `maxDebt = 0`, so their whole debt becomes excess debt: their next rebalance repays everything, and a profit report reverts unless it does. Set each to `type(uint256).max` in the same transaction (or Safe batch) as the upgrade.
Changing a factory implementation only affects vaults created afterwards.

## 8. Deployments and release files

| Path                         | Contents                                                                                                                                 |
| ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `deployments/<net>/*.json`   | hardhat-deploy artifacts: implementations and factory                                                                                    |
| `releases/<net>/<date>.json` | **Manifest:** factory, implementations, and every vault found from factory events (`type, address, name, symbol, asset, owner, version`) |
| `releases/scan-state.json`   | Last scanned block per factory                                                                                                           |
| `deploy-config/<net>/*.json` | Vault creation inputs                                                                                                                    |

Flow: `npm run deploy:<net>` → `create-vaults:<net>` / `create-whitelisted-vaults:<net>` → `release:<net>`.

Find vault addresses in the latest manifest under `releases/<net>/`. Manifest `owner` and `version` are values recorded at creation, so check the live `owner()` and `version()`, and the ERC-1967 implementation slot, on-chain.
