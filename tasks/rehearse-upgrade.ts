import { task } from 'hardhat/config';
import { context, skippedVaults } from '../helpers/release';
import { compareSnapshots, takeSnapshots } from '../helpers/snapshot';

interface Args {
  vaults?: string;
  release?: string;
}

task('rehearse-upgrade', 'On a fork: snapshot, upgrade, then diff, in one process so the fork keeps its state')
  .addOptionalParam('vaults', 'Comma-separated vault addresses (default: every vault in releases/<release>)')
  .addOptionalParam('release', 'Network whose releases/ and deployments/ to use')
  .setAction(async (args: Args, hre) => {
    const { local, release } = await context(hre, args.release);
    if (!local) throw new Error('rehearse-upgrade only runs on --network hardhat');
    await hre.run('compile', { quiet: true });
    const before = await takeSnapshots(hre, release, args.vaults);
    const { upgraded, skipped } = await hre.run('upgrade-vaults', { ...args, release, yes: true });
    if (upgraded.length === 0) throw new Error('Nothing was upgraded: check DEPLOYER, --release and --vaults');
    const after = await takeSnapshots(hre, release, args.vaults);
    // Not taken from upgrade-vaults' word: a vault in skip.json must come out unchanged even if it was upgraded
    const skip = skippedVaults(release);
    compareSnapshots(
      hre,
      before,
      after,
      upgraded.filter((a: string) => !skip.has(a.toLowerCase())),
    );
    console.log(`Rehearsal passed: ${upgraded.length} upgraded, ${skipped} skipped.`);
  });
