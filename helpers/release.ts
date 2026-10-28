import type { HardhatRuntimeEnvironment } from 'hardhat/types';
import fs from 'fs';
import path from 'path';
import { IMPLEMENTATION_ALIAS, type VaultType } from './vaults';

const DATE_FILE = /^(\d{4}-\d{2}-\d{2})\.json$/;

interface ReleaseFile {
  factory: { address: string } | null;
  vaultImpls: { vault: { address: string } | null; whitelisted: { address: string } | null };
  vaults: { address: string; type: VaultType }[];
}

function readReleases(network: string): ReleaseFile[] {
  const dir = path.join('releases', network);
  if (!fs.existsSync(dir)) throw new Error(`No releases/${network}; check --release`);
  return fs
    .readdirSync(dir)
    .filter((f) => DATE_FILE.test(f))
    .sort()
    .map((f) => JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')) as ReleaseFile);
}

export interface Target {
  address: string;
  /** From releases/<network> when listed; otherwise detected on chain, or unknown. */
  type?: VaultType;
}

/** `--vaults` if given, else every vault across the release files for `network`. */
export function targetVaults(network: string, vaults?: string): Target[] {
  const listed = new Map<string, Target>();
  for (const release of readReleases(network)) {
    for (const v of release.vaults) listed.set(v.address.toLowerCase(), { address: v.address, type: v.type });
  }
  // None listed (Hemi) leaves only the factory to act on
  if (!vaults) return [...listed.values()];
  const picked = new Map<string, Target>();
  for (const address of vaults.split(',').map((a) => a.trim())) {
    if (address) picked.set(address.toLowerCase(), listed.get(address.toLowerCase()) ?? { address });
  }
  if (picked.size === 0) throw new Error('--vaults has no addresses');
  return [...picked.values()];
}

/** Vaults (lowercase) the upgrade leaves alone, from releases/<network>/skip.json. Forge reads the same file. */
export function skippedVaults(network: string): Set<string> {
  const file = path.join('releases', network, 'skip.json');
  if (!fs.existsSync(file)) return new Set();
  const { skip } = JSON.parse(fs.readFileSync(file, 'utf8')) as { skip: { address: string }[] };
  return new Set(skip.map((v) => v.address.toLowerCase()));
}

/** Implementation address (lowercase) -> vault type, from every release file for `network`. */
export function knownImplementations(network: string): Map<string, VaultType> {
  const known = new Map<string, VaultType>();
  for (const { vaultImpls } of readReleases(network)) {
    if (vaultImpls.vault) known.set(vaultImpls.vault.address.toLowerCase(), 'Vault');
    if (vaultImpls.whitelisted) known.set(vaultImpls.whitelisted.address.toLowerCase(), 'WhitelistedVault');
  }
  return known;
}

/** The implementation's hardhat-deploy artifact for `network`, read by path so a fork run can use it too. */
export function implementationDeployment(
  network: string,
  type: VaultType,
): { address: string; bytecode: string } | undefined {
  const file = path.join('deployments', network, `${IMPLEMENTATION_ALIAS[type]}.json`);
  return fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : undefined;
}

export async function context(hre: HardhatRuntimeEnvironment, release?: string) {
  const network = hre.network.name;
  if (network === 'localhost') throw new Error('Use --network hardhat with FORK_NODE_URL to run on a fork');
  const local = network === 'hardhat';
  if (local && !release) throw new Error('On a fork, pass --release <network> (e.g. ethereum)');
  if (!local && release && release !== network) throw new Error(`--release must be ${network} on ${network}`);
  // Calls at the fork block need the remote chain's hardfork history, which Hardhat lacks for Hemi.
  if (local) await hre.network.provider.send('hardhat_mine', ['0x1']);
  return { local, release: release ?? network };
}

/**
 * Every factory generation for `network`: each release file's (never rewritten, so an old factory stays listed) plus
 * the one in deployments/. Lets a full run repoint an old factory whatever was deployed or released since.
 */
export function factoryAddresses(network: string): string[] {
  const all = new Map<string, string>();
  for (const { factory } of readReleases(network)) if (factory) all.set(factory.address.toLowerCase(), factory.address);
  const file = path.join('deployments', network, 'YieldVaultFactory.json');
  if (fs.existsSync(file)) {
    const { address } = JSON.parse(fs.readFileSync(file, 'utf8')) as { address: string };
    all.set(address.toLowerCase(), address);
  }
  return [...all.values()];
}
