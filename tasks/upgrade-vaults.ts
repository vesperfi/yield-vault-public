import { resolveOwnerRoute, resolveTxService } from '@bloq/safe-ops';
import { proposeStagedSafeBatches, stagedFilesThisRun, stageSafeTx } from '@bloq/safe-ops/hardhat';
import { task } from 'hardhat/config';
import { context, factoryAddresses, knownImplementations, skippedVaults, targetVaults } from '../helpers/release';
import { planFactory, planVault, printPlan, resolveImplementation, type Plan } from '../helpers/upgrade';
import { SOURCE_VERSION, TARGET_VERSION, type Hex, type VaultType } from '../helpers/vaults';

// Upgrades 1.0.0 vaults to 1.3.0 and raises every existing strategy's maxDebt to uncapped in the same
// transaction (they read 0 after the upgrade, which would recall all their debt on the next rebalance).
//
//   Vault with 0-1 strategy:  upgradeToAndCall(impl, updateMaxDebt(s, max))   one call, atomic on its own
//   Vault with 2+ strategies: upgradeToAndCall(impl, "") + updateMaxDebt(...)  only atomic inside a Safe batch
//
// Each upgrade is checked against the live storage layout first. A full run (no --vaults) also points every known
// factory (each release file's and the deployed one) at the new implementations, so an old factory keeps working
// whatever was deployed or released since. Vaults in releases/<net>/skip.json are left alone. Safe-owned contracts are
// staged into one Transaction Builder file per Safe when the caller is an owner or proposer; contracts the caller owns
// are sent directly (vaults only with 0-1 strategy). Others are skipped.
//
//   1. npx hardhat deploy --tags YieldVaultFactory --network <net>     1.3.0 implementations and a new factory
//   2. FORK_NODE_URL=<rpc> DEPLOYER=<caller> npx hardhat rehearse-upgrade --network hardhat --release <net>
//                                                     snapshot, upgrade, snapshot diff on a fork: same calldata as live
//   3. npx hardhat upgrade-vaults --network <net> --yes                                sends direct, stages Safe files
//   4. FORK_NODE_URL=<rpc> npx hardhat safe:rehearse --network hardhat --from <net>    replays the staged files
//   5. npx hardhat safe:propose --network <net>                                        then sign and execute
//   6. Once everything has executed, diff the block before the first upgrade tx with the block of the last:
//      npx hardhat snapshot-vaults --network <net> --block <first - 1> --out <pre.json>
//      npx hardhat snapshot-vaults --network <net> --block <last> --diff <pre.json>

interface UpgradeResult {
  upgraded: string[];
  skipped: number;
}

interface Args {
  vaults?: string;
  release?: string;
}

task('upgrade-vaults', `Upgrade ${SOURCE_VERSION} vaults and factories to ${TARGET_VERSION}`)
  .addOptionalParam('vaults', 'Comma-separated vault addresses (default: every vault in releases/<release>)')
  .addOptionalParam('release', 'Network whose releases/ and deployments/ to use (required on a fork)')
  .addFlag('yes', 'Send direct upgrades and stage Safe batch files (without it, only prints the plan)')
  .setAction(async (args: Args & { yes: boolean }, hre): Promise<UpgradeResult> => {
    const { local, release } = await context(hre, args.release);
    // Otherwise a fork runs as account[0], which owns nothing, and quietly finds nothing to upgrade.
    if (local && !process.env.DEPLOYER) throw new Error('On a fork, set DEPLOYER to the account that will run it live');
    await hre.run('compile', { quiet: true });
    const { deployer: caller } = await hre.getNamedAccounts();
    if (!caller) throw new Error("The 'deployer' named account isn't set");
    // A fork run tests the calls, not the caller's balance (which live needs on its own)
    if (local) await hre.network.provider.send('hardhat_setBalance', [caller, '0x56bc75e2d63100000']);

    // Lets a proposer (not only an owner) route through a Safe, on a fork as live. Without it, owners still route.
    const chainId = local ? hre.config.networks[release]?.chainId : Number(await hre.getChainId());
    const service = chainId
      ? await resolveTxService(chainId, { apiKey: process.env.SAFE_API_KEY }).catch((error: Error) => {
          console.warn(`Safe service unavailable, routing Safe owners only: ${error.message}`);
          return undefined;
        })
      : undefined;
    const route = (owner: string) =>
      resolveOwnerRoute(hre.network.provider, owner as Hex, caller as Hex, service ? { service } : {});
    const known = knownImplementations(release);
    const implementations = new Map<VaultType, string>();
    const implementationFor = async (type: VaultType) => {
      if (!implementations.has(type)) implementations.set(type, await resolveImplementation(hre, release, type, local));
      return implementations.get(type) as string;
    };

    const skipped = skippedVaults(release);
    const plans: Plan[] = [];
    for (const target of targetVaults(release, args.vaults)) {
      plans.push(await planVault(hre, route, known, target, implementationFor, release, skipped));
    }
    // A --vaults run is about those vaults only; factories move with a full run
    if (!args.vaults) {
      for (const factory of factoryAddresses(release))
        plans.push(await planFactory(hre, route, factory, implementationFor));
    }
    printPlan(caller, plans);

    const todo = plans.filter((p) => p.route !== 'skip');
    const result = { upgraded: todo.map((p) => p.address), skipped: plans.length - todo.length };
    if (todo.length === 0 || !args.yes) {
      console.log(
        todo.length
          ? '\nPlan only. Re-run with --yes to send direct calls and stage Safe files.'
          : '\nNothing to upgrade.'
      );
      return { upgraded: [], skipped: result.skipped };
    }

    // Safe calls first: if staging or the fork rehearsal fails, nothing has been sent yet. Staged as raw txs: through
    // catchUnknownSigner, a fork would impersonate the Safe and skip its execution path.
    for (const plan of todo.filter((p) => p.route === 'safe')) {
      for (const call of plan.calls) await stageSafeTx(hre, { from: plan.owner as string, ...call });
    }
    // On a fork this rehearses each file through its Safe; it never proposes.
    if (local) await proposeStagedSafeBatches(hre);

    for (const plan of todo.filter((p) => p.route === 'direct')) {
      for (const call of plan.calls) {
        const unsigned = await hre.deployments.catchUnknownSigner(
          hre.deployments.rawTx({ from: plan.owner as string, ...call, log: true }),
          { log: false }
        );
        if (unsigned) throw new Error(`Expected to sign for ${plan.owner} but hardhat-deploy could not`);
      }
    }

    if (!local) {
      for (const file of await stagedFilesThisRun(hre)) console.log(`Staged ${file}`);
      console.log(
        `\nNext: rehearse and propose any staged files, then diff once their Safes execute:\n` +
          `  FORK_NODE_URL=<${release} rpc> npx hardhat safe:rehearse --network hardhat --from ${release}\n` +
          `  npx hardhat safe:propose --network ${release}\n` +
          `  npx hardhat snapshot-vaults --network ${release} --block <n> --diff <pre.json>`
      );
    }
    return result;
  });
