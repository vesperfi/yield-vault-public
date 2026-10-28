import { task, types } from 'hardhat/config';
import { context, factoryAddresses, skippedVaults, targetVaults } from '../helpers/release';
import { snapshotFactory, snapshotVault, upgradeProblems } from '../helpers/snapshot';
import { upgradeBlocks } from '../helpers/upgrade-blocks';

// After the rollout, diffs each contract across its own upgrade (the block before its first upgrade event against the
// block of its last), so deposits or rebalances between batches executed apart don't count. Same rules as
// snapshot-vaults --diff. Needs an archive node that serves historical logs.

interface Args {
  from: number;
  vaults?: string;
  release?: string;
}

task('check-upgrades', 'After the rollout, check each contract across its own upgrade transaction')
  .addParam(
    'from',
    'Look for upgrade events from this block, e.g. the implementations deploy block',
    undefined,
    types.int,
  )
  .addOptionalParam('vaults', 'Comma-separated vault addresses (default: every vault in releases/<release>)')
  .addOptionalParam('release', 'Network whose releases/ and deployments/ to use (required on a fork)')
  .setAction(async (args: Args, hre) => {
    const { release } = await context(hre, args.release);
    await hre.run('compile', { quiet: true });
    const toBlock = await hre.ethers.provider.getBlockNumber();
    const skipped = skippedVaults(release);
    const vaults = targetVaults(release, args.vaults).map((v) => hre.ethers.getAddress(v.address));
    // Like upgrade-vaults, a --vaults run leaves factories out
    const factories = args.vaults ? [] : factoryAddresses(release).map((a) => hre.ethers.getAddress(a));
    const blocks = await upgradeBlocks(hre, [...vaults, ...factories], args.from, toBlock);

    console.log(`Upgrade events from block ${args.from} to ${toBlock}`);
    let failed = 0;
    for (const address of [...vaults, ...factories]) {
      const upgrade = blocks.get(address.toLowerCase());
      let label: string;
      let problems: string[];
      if (skipped.has(address.toLowerCase())) {
        label = 'skipped';
        problems = upgrade ? [`in skip.json but upgraded at block ${upgrade.last}`] : [];
      } else {
        const snapshot = vaults.includes(address) ? snapshotVault : snapshotFactory;
        const after = await snapshot(hre, address, upgrade?.last ?? toBlock);
        // No event: it must already be fully on the target
        const before = upgrade ? await snapshot(hre, address, upgrade.first - 1) : after;
        label = !upgrade
          ? 'no upgrade event'
          : `upgraded at ${upgrade.first === upgrade.last ? upgrade.last : `${upgrade.first}-${upgrade.last}`}`;
        problems = upgradeProblems(hre, before, after);
      }
      console.log(`  ${problems.length ? 'FAIL' : 'ok'} ${address} (${label})`);
      for (const p of problems) console.log(`      ✗ ${p}`);
      if (problems.length) failed++;
    }
    if (failed) throw new Error(`${failed} contract(s) do not match the expected upgrade`);
  });
