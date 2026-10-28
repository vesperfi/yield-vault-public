import type { HardhatRuntimeEnvironment } from 'hardhat/types';
import { factoryAddresses, targetVaults } from './release';
import { implementationOf, isRevert, TARGET_VERSION } from './vaults';

/** A vault's or the factory's state, flattened so before and after diff field by field. */
export type Snapshot = Record<string, string>;

/** Every target vault and the factory, all read at `block`. */
export interface Snapshots {
  block: number;
  contracts: Record<string, Snapshot>;
}

const STRATEGY_FIELDS = ['active', 'totalDebt', 'totalLoss', 'totalProfit', 'debtRatio', 'maxDebt'];
const MAX = (2n ** 256n - 1n).toString();
const FACTORY_IMPLEMENTATIONS = {
  vaultImplementation: 'YieldVault',
  whitelistedVaultImplementation: 'WhitelistedYieldVault',
};

export async function snapshotVault(hre: HardhatRuntimeEnvironment, address: string, blockTag: number) {
  const at = { blockTag };
  const vault = await hre.ethers.getContractAt('WhitelistedYieldVault', address);
  const strategies = await vault.getStrategies(at);
  const list = (a: string[]) => a.join(',');
  const snapshot: Snapshot = {
    implementation: await implementationOf(hre, address, blockTag),
    version: await vault.version(at),
    name: await vault.name(at),
    symbol: await vault.symbol(at),
    decimals: String(await vault.decimals(at)),
    asset: await vault.asset(at),
    owner: await vault.owner(at),
    vaultRewards: await vault.vaultRewards(at),
    paused: String(await vault.paused(at)),
    shutdown: String(await vault.isShutdown(at)),
    totalAssets: String(await vault.totalAssets(at)),
    totalSupply: String(await vault.totalSupply(at)),
    totalDebt: String(await vault.totalDebt(at)),
    totalDebtRatio: String(await vault.totalDebtRatio(at)),
    'convertToAssets(1e18)': String(await vault.convertToAssets(10n ** 18n, at)),
    performanceFee: String(await vault.performanceFee(at)),
    minimumDepositLimit: String(await vault.minimumDepositLimit(at)),
    keepers: list([...(await vault.keepers(at))].sort()),
    maintainers: list([...(await vault.maintainers(at))].sort()),
    withdrawQueue: list([...(await vault.getWithdrawQueue(at))]),
    strategies: list([...strategies]),
  };
  const whitelist = await vault.whitelist(at).catch((error) => {
    if (!isRevert(error)) throw error;
  });
  if (whitelist) snapshot.whitelist = list([...whitelist].sort());

  for (const strategy of strategies) {
    // Raw, since 1.0.0 returns 5 fields and 1.3.0 appends maxDebt
    const data = vault.interface.encodeFunctionData('getStrategyConfig', [strategy]);
    const raw = await hre.ethers.provider.call({ to: address, data, blockTag });
    const types = ['bool', ...Array((raw.length - 2) / 64 - 1).fill('uint256')];
    const values = hre.ethers.AbiCoder.defaultAbiCoder().decode(types, raw);
    values.forEach((v, n) => (snapshot[`${strategy}.${STRATEGY_FIELDS[n]}`] = String(v)));
    snapshot[`${strategy}.excessDebt`] = String(await vault.excessDebt(strategy, at));
  }
  return snapshot;
}

/** The factory, with the version and type of each implementation it clones, so a swapped one shows. */
export async function snapshotFactory(hre: HardhatRuntimeEnvironment, address: string, blockTag: number) {
  const at = { blockTag };
  const factory = await hre.ethers.getContractAt('YieldVaultFactory', address);
  const snapshot: Snapshot = { owner: await factory.owner(at) };
  const implementations = {
    vaultImplementation: await factory.vaultImplementation(at),
    // Older factories (Hemi) have no whitelisted implementation
    whitelistedVaultImplementation: await factory.whitelistedVaultImplementation(at).catch((error) => {
      if (!isRevert(error)) throw error;
    }),
  };
  for (const [key, implementation] of Object.entries(implementations)) {
    if (!implementation || implementation === hre.ethers.ZeroAddress) continue;
    const impl = await hre.ethers.getContractAt('YieldVault', implementation);
    snapshot[key] = implementation;
    snapshot[`${key}.version`] = await impl.version(at);
    // vaultType() only exists from 1.3.0
    const vaultType = await impl.vaultType(at).catch((error) => {
      if (!isRevert(error)) throw error;
    });
    if (vaultType) snapshot[`${key}.vaultType`] = vaultType;
  }
  return snapshot;
}

export async function takeSnapshots(
  hre: HardhatRuntimeEnvironment,
  release: string,
  vaults?: string,
  block?: number,
): Promise<Snapshots> {
  const blockTag = block ?? (await hre.ethers.provider.getBlockNumber());
  const contracts: Record<string, Snapshot> = {};
  for (const { address } of targetVaults(release, vaults)) {
    contracts[hre.ethers.getAddress(address)] = await snapshotVault(hre, address, blockTag);
  }
  // Like upgrade-vaults, a --vaults run leaves factories out
  for (const factory of vaults ? [] : factoryAddresses(release)) {
    contracts[factory] = await snapshotFactory(hre, factory, blockTag);
  }
  return { block: blockTag, contracts };
}

/**
 * What an upgrade may change: implementations, the version (which must reach 1.3.0), and maxDebt appearing as
 * type(uint256).max. On the factory, every implementation must be a 1.3.0 of the right type. Everything else must match.
 */
export function upgradeProblems(hre: HardhatRuntimeEnvironment, before: Snapshot, after: Snapshot): string[] {
  const problems: string[] = [];
  for (const key of new Set([...Object.keys(before), ...Object.keys(after)])) {
    const [b, a] = [before[key], after[key]];
    if (/implementation$/i.test(key)) continue;
    if (key === 'version' || key.endsWith('.version')) {
      if (a !== TARGET_VERSION) problems.push(`${key} is ${a}, not ${TARGET_VERSION}`);
    } else if (key.endsWith('.vaultType')) {
      const expected = FACTORY_IMPLEMENTATIONS[key.split('.')[0] as keyof typeof FACTORY_IMPLEMENTATIONS];
      if (a !== hre.ethers.id(expected)) problems.push(`${key.split('.')[0]} is not a ${expected}`);
    } else if (key.endsWith('.maxDebt') && b === undefined) {
      if (a !== MAX) problems.push(`${key}: ${a ?? '(none)'}, not type(uint256).max`);
    } else if (b !== a) problems.push(`${key}: ${b ?? '(none)'} -> ${a ?? '(none)'}`);
  }
  for (const key of Object.keys(FACTORY_IMPLEMENTATIONS)) {
    if (after[key] && !after[`${key}.vaultType`])
      problems.push(`${key} has no vaultType(), so it is not ${TARGET_VERSION}`);
  }
  return problems;
}

function identicalProblems(before: Snapshot, after: Snapshot): string[] {
  const keys = new Set([...Object.keys(before), ...Object.keys(after)]);
  return [...keys]
    .filter((k) => before[k] !== after[k])
    .map((k) => `${k}: ${before[k] ?? '(none)'} -> ${after[k] ?? '(none)'}`);
}

/** `upgraded` contracts must show exactly the upgrade; every other contract must be unchanged. */
export function compareSnapshots(
  hre: HardhatRuntimeEnvironment,
  before: Snapshots,
  after: Snapshots,
  upgraded: string[],
) {
  console.log(`Comparing block ${before.block} with block ${after.block}`);
  const expectUpgrade = new Set(upgraded.map((a) => a.toLowerCase()));
  let failed = 0;
  for (const address of new Set([...Object.keys(before.contracts), ...Object.keys(after.contracts)])) {
    const [b, a] = [before.contracts[address], after.contracts[address]];
    const upgrade = expectUpgrade.has(address.toLowerCase());
    const problems =
      !b || !a ? ['missing from one snapshot'] : upgrade ? upgradeProblems(hre, b, a) : identicalProblems(b, a);
    console.log(`  ${problems.length ? 'FAIL' : 'ok'} ${address} (${upgrade ? 'upgraded' : 'unchanged'})`);
    for (const p of problems) console.log(`      ✗ ${p}`);
    if (problems.length) failed++;
  }
  if (failed) throw new Error(`${failed} contract(s) do not match the expected upgrade`);
}
