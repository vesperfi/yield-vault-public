import { task, types } from 'hardhat/config';
import fs from 'fs';
import path from 'path';
import { context, skippedVaults } from '../helpers/release';
import { compareSnapshots, takeSnapshots } from '../helpers/snapshot';

interface Args {
  vaults?: string;
  release?: string;
  block?: number;
  out?: string;
  diff?: string;
}

task('snapshot-vaults', 'Snapshot vault and factory state, and/or diff it against an earlier snapshot')
  .addOptionalParam('vaults', 'Comma-separated vault addresses (default: every vault in releases/<release>)')
  .addOptionalParam('release', 'Network whose releases/ and deployments/ to use (required on a fork)')
  .addOptionalParam(
    'block',
    'Read at this block (default: latest), e.g. the Safe execution block - 1',
    undefined,
    types.int,
  )
  .addOptionalParam('out', 'Write the snapshot to this JSON file')
  .addOptionalParam('diff', 'Compare with this earlier snapshot; every vault outside skip.json must be upgraded')
  .setAction(async (args: Args, hre) => {
    if (!args.out && !args.diff) throw new Error('Pass --out, --diff or both');
    const { release } = await context(hre, args.release);
    await hre.run('compile', { quiet: true });
    const snapshots = await takeSnapshots(hre, release, args.vaults, args.block);
    if (args.out) {
      fs.mkdirSync(path.dirname(args.out), { recursive: true });
      fs.writeFileSync(args.out, `${JSON.stringify(snapshots, null, 2)}\n`);
      console.log(
        `Wrote ${Object.keys(snapshots.contracts).length} contracts at block ${snapshots.block} to ${args.out}`,
      );
    }
    if (args.diff) {
      // Once the rollout is done, every vault outside skip.json (and every factory, in a full run) is upgraded
      const skipped = skippedVaults(release);
      const upgraded = Object.keys(snapshots.contracts).filter((a) => !skipped.has(a.toLowerCase()));
      compareSnapshots(hre, JSON.parse(fs.readFileSync(args.diff, 'utf8')), snapshots, upgraded);
    }
  });
