# Vesper Yield: System Overview

How capital moves from depositors through vaults and strategies into external protocols, and which contract is responsible for what. Audience: developers and auditors. The documents linked at the end go into each layer in detail.

## 1. The three layers

```mermaid
flowchart LR
    D["Depositors<br/>users, Vetro and Vesper2 treasuries"]
    V["Pool<br/>YieldVault / WhitelistedYieldVault<br/>(legacy VPool)"]
    S["Strategies<br/>one per protocol integration"]
    P["External protocols<br/>Morpho, Aave, Curve, Lagoon, ..."]

    D -- "deposit" --> V
    V -- "withdraw" --> D
    V -- "credit line" --> S
    S -- "profit + payback,<br/>withdraw on demand" --> V
    S -- "deploy" --> P
    P -- "exit + yield" --> S
```

| Layer                 | Contracts                                                                            | Repo                                                                            | Job                                                                                                                            |
| --------------------- | ------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| **Pool**              | `YieldVault`, `WhitelistedYieldVault` (current); `VPool` + `PoolAccountant` (legacy) | `bloqpriv/yield-vault`; legacy in `vesperfi/vesper-contracts` (`vesper-pools/`) | Holds deposits, issues shares, allocates capital to strategies by debt ratio, books reported profit and loss, pays withdrawals |
| **Strategy**          | `Strategy` base and one contract per protocol family                                 | `bloqpriv/vesper-strategies`                                                    | Borrows from one pool, deploys into one external protocol, values the position and reports the result                          |
| **External protocol** | Morpho, Aave, Compound, Curve/StakeDAO/Convex, Lagoon, Cap, …                        | third party                                                                     | Custody and yield of the deployed position                                                                                     |

**Pools.** A `YieldVault` is the modern version of the classic Vesper pool: an upgradeable ERC-4626 vault. New pools are always YieldVaults; no new `VPool` is deployed. Both kinds expose the core calls a strategy makes (`token`, `governor`, `totalDebtOf`, `excessDebt`, `reportEarning`, `reportLoss`), so the same strategy contracts serve either. `repayDebt` and `creditLimit` exist only on YieldVault, so the cross-chain strategies need one, and a few strategy views (`isActive`, `poolAccountant`) work only against a VPool. A `WhitelistedYieldVault` is a YieldVault that only lets whitelisted addresses deposit and withdraw. This page says **pool** for either kind and **vault** for YieldVault only.

Deployed vaults report `version()` 1.0.0 until upgraded, and that version lacks several 1.3.0 features described here (see "Live vs source" in the [YieldVault technical overview](yield-vault.md)).

**Depositors.** Anyone holding shares of a pool. Products built on top, such as **Vetro** and **Vesper2**, are depositors like any other: their treasuries hold shares of a `WhitelistedYieldVault`. Nothing in the vault or strategy contracts treats them differently.

## 2. Life of a deposit

```mermaid
sequenceDiagram
    actor U as Depositor
    participant V as YieldVault
    actor K as Strategy keeper
    participant S as Strategy
    participant P as Protocol

    U->>V: deposit(assets)
    V-->>U: shares (asset stays idle)
    K->>S: rebalance(minProfit, maxLoss)
    S->>V: reportEarning(profit, loss, payback)
    V->>S: net settlement: credit line minus profit and payback, either direction
    S->>P: deploy collateral
    Note over S,P: yield accrues outside the vault's books
    K->>S: rebalance(minProfit, maxLoss)
    S->>V: reportEarning(profit, 0, payback): share price rises in one step
    U->>V: withdraw(assets)
    opt idle is short
        V->>S: withdraw(min(remaining shortfall, strategy debt)), in withdraw-queue order
        S->>P: exit
        S-->>V: assets actually freed
    end
    V-->>U: assets
```

1. **Deposit.** A depositor deposits the pool's asset and receives shares. The asset stays idle in the pool.
2. **Allocation.** Each strategy has a debt ratio (share of `totalAssets`, in BPS) and, from vault version 1.3.0, a `maxDebt` cap. The pool never pushes funds: when the strategy's keeper calls `rebalance`, the strategy reports to the pool, and the pool sends it whatever credit line it has room for.
3. **Yield.** The strategy deploys the collateral into its protocol. Yield accrues there, outside the pool's books.
4. **Report.** At its next `rebalance`, the strategy values its position (`tvl`) against its debt and reports profit or loss. Profit raises the share price in one step, minus a performance fee minted as shares to the strategy's fee collector. A loss lowers the strategy's debt and its debt ratio, and a single loss of at least 10% of `totalAssets` pauses deposits (1.3.0). The pool does not verify the reported numbers, so every strategy's valuation is part of the pool's trust base.
5. **Rebalancing the allocation.** If a strategy holds more than its limit (debt ratio lowered, deposits withdrawn, vault shut down), the pool asks it to repay the excess at that same report.
6. **Withdraw.** The pool pays from idle first. If idle is short, it walks its withdraw queue and calls `strategy.withdraw(amount)` on each strategy in order, crediting what actually arrives. A strategy may deliver less than asked, for example when its protocol has a cooldown or limited liquidity. If the total still falls short, the withdrawal reverts.

Share price is book value: yield and losses reach depositors only when a strategy reports them.

## 3. Who controls what

| Role                      | Where                                 | Powers                                                                                                                                                                                                                              |
| ------------------------- | ------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Vault owner               | YieldVault `owner()` (usually a Safe) | Add and remove strategies, fees, upgrades of the vault. Also the **governor** of every strategy attached to it: strategy upgrades, swapper, fee collector, strategy keepers                                                         |
| Vault keeper / maintainer | YieldVault role sets                  | Pause and shutdown, appoint keepers and maintainers (keeper); debt ratios, withdraw queue and whitelist (maintainer); both can lower `maxDebt`                                                                                      |
| Strategy keeper           | Strategy role set (a bot)             | `rebalance`, reward claims and protocol-specific operations, within bounds it supplies (`minProfit`, `maxLoss`, `minOut`). It cannot send collateral anywhere except the pool, the protocol (or, cross-chain, the bridge) or a swap |
| Strategy                  | The strategy contract                 | Report profit, loss and repayments for itself only                                                                                                                                                                                  |

The full trust model for strategies, including the swapper and per-family valuation rules, is in the strategies overview.

## 4. Where to read next

| Topic                                                                                                               | Document                                                                                                                                                      |
| ------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Vault accounting, `reportEarning` order of operations, credit line and excess debt, withdraw queue, roles, shutdown | [YieldVault technical overview](yield-vault.md)                                                                                                               |
| Strategy base contract, rebalance flow, trust model, strategy families                                              | [Vesper Strategies technical overview](https://github.com/bloqpriv/vesper-strategies/blob/main/docs/vesper-strategies.md)                                     |
| One protocol integration in depth                                                                                   | [Strategy documentation index](https://github.com/bloqpriv/vesper-strategies/blob/main/docs/strategies/README.md)                                             |
| Deployed addresses                                                                                                  | `releases/` in each repo (`releases/<net>/<date>.json` here, `releases/latest.json` in vesper-strategies); confirm owner, version and implementation on-chain |
