import { assertUpgradeSafety } from '@bloq/upgrade-safety';
import type { resolveOwnerRoute } from '@bloq/safe-ops';
import type { HardhatRuntimeEnvironment } from 'hardhat/types';
import { implementationDeployment, type Target } from './release';
import {
  CONTRACT_NAME,
  detectVaultType,
  IMPLEMENTATION_ALIAS,
  isRevert,
  SOURCE_VERSION,
  TARGET_VERSION,
  type Hex,
  type VaultType,
} from './vaults';

export interface Plan {
  address: string;
  label: string;
  route: 'direct' | 'safe' | 'skip';
  reason?: string;
  owner?: string;
  strategies?: number;
  calls: { to: Hex; data: Hex }[];
}

export async function planVault(
  hre: HardhatRuntimeEnvironment,
  route: (owner: string) => ReturnType<typeof resolveOwnerRoute>,
  known: Map<string, VaultType>,
  target: Target,
  implementationFor: (type: VaultType) => Promise<string>,
  release: string,
  skipped: Set<string>,
): Promise<Plan> {
  const address = hre.ethers.getAddress(target.address);
  const skip = (reason: string, extra: Partial<Plan> = {}): Plan => ({
    address,
    label: 'Vault',
    route: 'skip',
    reason,
    calls: [],
    ...extra,
  });

  const vault = await hre.ethers.getContractAt('YieldVault', address);
  const version = await vault.version();
  if (version !== SOURCE_VERSION) return skip(`version is ${version}`);

  const type = await detectVaultType(hre, address, known);
  if (!type) return skip(`implementation is not a known ${SOURCE_VERSION} release`);
  if (target.type && target.type !== type) return skip(`releases/ says ${target.type} but it is a ${type}`);

  const owner = await vault.owner();
  if (skipped.has(address.toLowerCase())) return skip('in releases/<network>/skip.json', { label: type, owner });
  const ownerRoute = await route(owner);
  if (ownerRoute.kind === 'skip') return skip(ownerRoute.reason, { label: type, owner });

  const strategies = [...(await vault.getStrategies())];
  if (ownerRoute.kind === 'direct' && strategies.length > 1) {
    return skip(`caller owns it but ${strategies.length} strategies can't be uncapped atomically`, {
      label: type,
      owner,
    });
  }

  const implementation = await implementationFor(type);
  // Never stage an upgrade the Safe would sign blindly: the new layout must be compatible with the live one
  const { notes } = await assertUpgradeSafety(hre, address, CONTRACT_NAME[type], { deploymentsNetwork: release });
  for (const note of notes) console.log(`${address}: ${note}`);
  const iface = vault.interface;
  const uncap = (s: string) => iface.encodeFunctionData('updateMaxDebt', [s, hre.ethers.MaxUint256]) as Hex;
  const upgrade = (data: string) => iface.encodeFunctionData('upgradeToAndCall', [implementation, data]) as Hex;
  const to = address as Hex;
  const calls =
    strategies.length <= 1
      ? [{ to, data: upgrade(strategies[0] ? uncap(strategies[0]) : '0x') }]
      : [{ to, data: upgrade('0x') }, ...strategies.map((s) => ({ to, data: uncap(s) }))];

  return { address, label: type, route: ownerRoute.kind, owner, strategies: strategies.length, calls };
}

/** The live factory, so new vaults are created on the new implementations too. */
export async function planFactory(
  hre: HardhatRuntimeEnvironment,
  route: (owner: string) => ReturnType<typeof resolveOwnerRoute>,
  address: string,
  implementationFor: (type: VaultType) => Promise<string>,
): Promise<Plan> {
  const factory = await hre.ethers.getContractAt('YieldVaultFactory', address);
  const owner = await factory.owner();
  const plan: Plan = { address, label: 'Factory', route: 'skip', owner, calls: [] };

  const iface = factory.interface;
  const updates: [VaultType, string, (implementation: string) => string][] = [
    ['Vault', await factory.vaultImplementation(), (i) => iface.encodeFunctionData('updateImplementation', [i])],
  ];
  // Older factories (Hemi) only create plain vaults and have no whitelisted implementation
  const whitelisted = await factory.whitelistedVaultImplementation().catch((error) => {
    if (!isRevert(error)) throw error;
  });
  if (whitelisted !== undefined) {
    updates.push([
      'WhitelistedVault',
      whitelisted,
      (i) => iface.encodeFunctionData('updateWhitelistedImplementation', [i]),
    ]);
  }
  for (const [type, current, encode] of updates) {
    const implementation = await implementationFor(type);
    if (current.toLowerCase() !== implementation.toLowerCase()) {
      plan.calls.push({ to: address as Hex, data: encode(implementation) as Hex });
    }
  }
  if (plan.calls.length === 0) return { ...plan, reason: `already on ${TARGET_VERSION}` };

  const ownerRoute = await route(owner);
  return ownerRoute.kind === 'skip'
    ? { ...plan, calls: [], reason: ownerRoute.reason }
    : { ...plan, route: ownerRoute.kind };
}

/**
 * The 1.3.0 implementation deployed on `release`, which must be the current build. On a fork before that deployment
 * exists, a fresh one, which rehearses the flow but not the exact live calldata.
 */
export async function resolveImplementation(
  hre: HardhatRuntimeEnvironment,
  release: string,
  type: VaultType,
  local: boolean,
): Promise<string> {
  const contract = CONTRACT_NAME[type];
  const deployment = implementationDeployment(release, type);
  const { bytecode } = await hre.artifacts.readArtifact(contract);
  let address = deployment?.bytecode === bytecode ? deployment.address : undefined;
  if (!address) {
    const problem = `deployments/${release}/${IMPLEMENTATION_ALIAS[type]} ${
      deployment ? 'is not the current build' : 'is missing'
    }`;
    if (!local) throw new Error(`${problem}; run: npx hardhat deploy --tags ${contract} --network ${release}`);
    console.warn(`${problem}: rehearsing with a fresh one, not the live calldata`);
    // Plain ethers, so nothing lands in deployments/hardhat, which would pin it to the first chain forked.
    address = await (await hre.ethers.deployContract(contract)).getAddress();
  }

  const impl = await hre.ethers.getContractAt('YieldVault', address);
  const [version, vaultType] = await Promise.all([impl.version(), impl.vaultType()]).catch(() => ['', '']);
  if (version !== TARGET_VERSION || vaultType !== hre.ethers.id(contract)) {
    throw new Error(`${contract} at ${address} is not a ${TARGET_VERSION} ${contract} on this chain`);
  }
  return address;
}

export function printPlan(caller: string, plans: Plan[]) {
  console.log(`Caller: ${caller}\n`);
  console.table(
    plans.map((p) => ({
      address: p.address,
      type: p.label,
      owner: p.owner ?? '',
      route: p.route,
      calls: p.calls.length,
      strategies: p.strategies ?? '',
      note: p.reason ?? '',
    })),
  );
}
