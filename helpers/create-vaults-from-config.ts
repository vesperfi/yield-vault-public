import type { HardhatRuntimeEnvironment } from 'hardhat/types';
import { Interface } from 'ethers';
import fs from 'fs';
import path from 'path';

const FACTORY = 'YieldVaultFactory';
const FORCE_ENV = 'ALLOW_DUPLICATE_VAULT';
const DATE_FILE = /^(\d{4}-\d{2}-\d{2})\.json$/;

interface VaultSpec {
  name: string;
  symbol: string;
  asset: string;
  owner?: string;
}

interface ReleaseVaultEntry {
  symbol: string;
  asset: string;
  address: string;
  type: string;
}

export interface CreateVaultsOptions {
  factoryMethod: 'createVault' | 'createWhitelistedVault';
  eventName: 'VaultCreated' | 'WhitelistedVaultCreated';
  configFile: string;
  label: string;
}

function loadExistingVaults(network: string): ReleaseVaultEntry[] {
  const dir = path.join('releases', network);
  if (!fs.existsSync(dir)) return [];
  const files = fs.readdirSync(dir).filter((f) => DATE_FILE.test(f));
  const merged: ReleaseVaultEntry[] = [];
  const seen = new Set<string>();
  for (const f of files) {
    const manifest: { vaults: ReleaseVaultEntry[] } = JSON.parse(
      fs.readFileSync(path.join(dir, f), 'utf8'),
    );
    for (const v of manifest.vaults) {
      const k = v.address.toLowerCase();
      if (seen.has(k)) continue;
      seen.add(k);
      merged.push(v);
    }
  }
  return merged;
}

function matchingVault(existing: ReleaseVaultEntry[], spec: VaultSpec): ReleaseVaultEntry | null {
  const symbol = spec.symbol.toLowerCase();
  const asset = spec.asset.toLowerCase();
  return existing.find((v) => v.symbol.toLowerCase() === symbol && v.asset.toLowerCase() === asset) ?? null;
}

export async function createVaultsFromConfig(
  hre: HardhatRuntimeEnvironment,
  opts: CreateVaultsOptions,
): Promise<void> {
  const { deployments, getNamedAccounts, network } = hre;
  const { get, execute, log } = deployments;
  const { deployer } = await getNamedAccounts();

  const configPath = path.join('deploy-config', network.name, opts.configFile);
  if (!fs.existsSync(configPath)) {
    log(`No ${opts.label} config at ${configPath}; skipping.`);
    return;
  }

  const specs: VaultSpec[] = JSON.parse(fs.readFileSync(configPath, 'utf8'));
  if (specs.length === 0) {
    log(`Config ${configPath} is empty; nothing to create.`);
    return;
  }

  // Sync release first so the idempotency check below sees any out-of-band creates.
  log(`Syncing release before idempotency check...`);
  await hre.run('create-release');

  const factoryDeployment = await get(FACTORY);
  const factoryInterface = new Interface(factoryDeployment.abi);
  const existing = loadExistingVaults(network.name);
  const forceAllowed = process.env[FORCE_ENV] === '1';

  let createdCount = 0;

  for (const spec of specs) {
    const owner = spec.owner ?? deployer;
    const dup = matchingVault(existing, spec);

    if (dup) {
      if (!forceAllowed) {
        log(
          `WARN ${opts.label} '${spec.symbol}' for asset ${spec.asset} already exists at ${dup.address} ` +
            `(type=${dup.type}). Skipping. Set ${FORCE_ENV}=1 to create a duplicate.`,
        );
        continue;
      }
      log(`${FORCE_ENV}=1: creating duplicate ${opts.label} '${spec.symbol}' alongside existing ${dup.address}`);
    }

    log(`Creating ${opts.label} '${spec.symbol}' (asset=${spec.asset}, owner=${owner})...`);
    const receipt = await execute(
      FACTORY,
      { from: deployer, log: true },
      opts.factoryMethod,
      spec.name,
      spec.symbol,
      spec.asset,
      owner,
    );

    const parsed = (receipt.logs ?? [])
      .map((l) => {
        try {
          return factoryInterface.parseLog(l);
        } catch {
          return null;
        }
      })
      .find((e) => e?.name === opts.eventName);
    if (!parsed) throw new Error(`${opts.eventName} event missing from receipt`);
    const vaultAddress: string = parsed.args.vault;

    log(`${opts.label} '${spec.symbol}' deployed at: ${vaultAddress}`);
    createdCount++;
  }

  if (createdCount > 0) {
    log(`Triggering create-release to sync ${createdCount} new ${opts.label}(s)...`);
    await hre.run('create-release');
  }
}
