import { task } from 'hardhat/config';
import { JsonRpcProvider, Contract, EventLog, ZeroAddress } from 'ethers';
import fs from 'fs';
import path from 'path';

const DATE_FILE = /^(\d{4}-\d{2}-\d{2})\.json$/;
const VERSION_ABI = ['function version() view returns (string)'];
const OWNER_ABI = ['function owner() view returns (address)'];

const FACTORY_NAME = 'YieldVaultFactory';
const VAULT_IMPL_NAME = 'YieldVault_Implementation';
const WHITELISTED_IMPL_NAME = 'WhitelistedYieldVault_Implementation';
const EVENT_CHUNK_SIZE = 10_000;
const SCAN_STATE_FILE = path.join('releases', 'scan-state.json');

type VaultType = 'Vault' | 'WhitelistedVault';

interface ContractRef {
  address: string;
  version: string | null;
  deployer: string;
  block: number;
  tx: string;
}

interface VaultEntry {
  type: VaultType;
  address: string;
  name: string;
  symbol: string;
  asset: string;
  owner: string;
  version: string | null;
  block: number;
  tx: string;
}

interface ReleaseManifest {
  network: string;
  chainId: number;
  releasedAt: string;
  factory: ContractRef;
  vaultImpls: {
    vault: ContractRef | null;
    whitelisted: ContractRef | null;
  };
  vaults: VaultEntry[];
}

// On-disk shape of dated release files. The scan cursor used to live here as
// `lastScannedBlock`; it now lives in releases/scan-state.json. The field is read
// once (for cursor migration) from older files, then dropped on the next write.
type StoredManifest = ReleaseManifest & { lastScannedBlock?: number };

// Central scan cursor: network -> lowercased factory address -> last block scanned.
// Lives in releases/scan-state.json so incremental re-scans never touch the dated
// release files (which only change when release content changes: a new vault,
// impl update, or a vault owner change).
interface ScanState {
  updatedAt: string;
  networks: Record<string, Record<string, number>>;
}

interface Artifact {
  address: string;
  abi: { name?: string; type?: string; inputs?: unknown[] }[];
  transactionHash?: string;
  receipt?: { from?: string; blockNumber?: number };
}

interface FactoryRef {
  address: string;
  abi: Artifact['abi'];
  deployBlock: number;
  deployTx: string;
  deployer: string;
  isCurrent: boolean;
}

const EVENT_FOR_TYPE: Record<VaultType, string> = {
  Vault: 'VaultCreated',
  WhitelistedVault: 'WhitelistedVaultCreated',
};

function readArtifact(networkDir: string, name: string): Artifact | null {
  const file = path.join(networkDir, `${name}.json`);
  if (!fs.existsSync(file)) return null;
  return JSON.parse(fs.readFileSync(file, 'utf8'));
}

function listReleaseFiles(network: string): string[] {
  const dir = path.join('releases', network);
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((f) => DATE_FILE.test(f))
    .map((f) => path.join(dir, f));
}

function previousStateForFactory(network: string, factoryAddress: string): Omit<StoredManifest, 'network'> | null {
  const target = factoryAddress.toLowerCase();
  for (const file of listReleaseFiles(network)) {
    const m: StoredManifest = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (m.factory.address.toLowerCase() === target) {
      const { network: _omit, ...rest } = m;
      return rest;
    }
  }
  return null;
}

function readScanState(): ScanState {
  if (!fs.existsSync(SCAN_STATE_FILE)) return { updatedAt: '', networks: {} };
  const parsed = JSON.parse(fs.readFileSync(SCAN_STATE_FILE, 'utf8')) as Partial<ScanState>;
  return { updatedAt: parsed.updatedAt ?? '', networks: parsed.networks ?? {} };
}

function getCursor(state: ScanState, network: string, factory: string): number | null {
  const v = state.networks[network]?.[factory.toLowerCase()];
  return typeof v === 'number' ? v : null;
}

function setCursor(state: ScanState, network: string, factory: string, block: number): void {
  (state.networks[network] ??= {})[factory.toLowerCase()] = block;
}

function writeScanState(state: ScanState): void {
  state.updatedAt = new Date().toISOString();
  fs.mkdirSync('releases', { recursive: true });
  fs.writeFileSync(SCAN_STATE_FILE, JSON.stringify(state, null, 2) + '\n');
}

function discoverFactories(networkName: string): FactoryRef[] {
  const networkDir = path.join('deployments', networkName);
  const currentArtifact = fs.existsSync(networkDir) ? readArtifact(networkDir, FACTORY_NAME) : null;
  const abiSource = currentArtifact?.abi ?? [];
  const refs: FactoryRef[] = [];
  const seen = new Set<string>();

  if (currentArtifact) {
    refs.push({
      address: currentArtifact.address,
      abi: currentArtifact.abi,
      deployBlock: currentArtifact.receipt?.blockNumber ?? 0,
      deployTx: currentArtifact.transactionHash ?? '',
      deployer: currentArtifact.receipt?.from ?? '',
      isCurrent: true,
    });
    seen.add(currentArtifact.address.toLowerCase());
  }

  for (const file of listReleaseFiles(networkName)) {
    const data: ReleaseManifest = JSON.parse(fs.readFileSync(file, 'utf8'));
    const fac = data.factory;
    const lower = fac.address.toLowerCase();
    if (seen.has(lower)) continue;
    seen.add(lower);
    refs.push({
      address: fac.address,
      abi: abiSource, // Reuse current ABI; hasEvent/tryView guards handle older factories.
      deployBlock: fac.block,
      deployTx: fac.tx,
      deployer: fac.deployer,
      isCurrent: false,
    });
  }

  return refs;
}

async function blockTimestamp(provider: JsonRpcProvider, blockNumber: number): Promise<{ date: string; iso: string }> {
  const b = await provider.getBlock(blockNumber);
  const ts = new Date((b?.timestamp ?? 0) * 1000);
  return { date: ts.toISOString().slice(0, 10), iso: ts.toISOString() };
}

async function readVersion(provider: JsonRpcProvider, address: string): Promise<string | null> {
  try {
    const c = new Contract(address, VERSION_ABI, provider);
    return await c.version();
  } catch {
    return null;
  }
}

async function buildImplRef(
  factoryView: string,
  artifact: Artifact | null,
  provider: JsonRpcProvider,
  prevRef: ContractRef | null,
): Promise<ContractRef | null> {
  if (!factoryView || factoryView === ZeroAddress) return null;
  const version = await readVersion(provider, factoryView);
  const matches = artifact && artifact.address.toLowerCase() === factoryView.toLowerCase();
  if (matches) {
    return {
      address: artifact.address,
      version,
      deployer: artifact.receipt?.from ?? '',
      block: artifact.receipt?.blockNumber ?? 0,
      tx: artifact.transactionHash ?? '',
    };
  }
  // No current artifact (e.g. a historical factory generation): deployer/block/tx can't
  // be re-derived from chain. Preserve previously-curated metadata when the impl address
  // is unchanged instead of blanking it.
  if (prevRef && prevRef.address.toLowerCase() === factoryView.toLowerCase()) {
    return {
      address: factoryView,
      version: version ?? prevRef.version,
      deployer: prevRef.deployer,
      block: prevRef.block,
      tx: prevRef.tx,
    };
  }
  return { address: factoryView, version, deployer: '', block: 0, tx: '' };
}

async function queryFilterChunked(
  factory: Contract,
  filter: ReturnType<Contract['filters'][string]>,
  fromBlock: number,
  toBlock: number,
): Promise<EventLog[]> {
  const out: EventLog[] = [];
  for (let start = fromBlock; start <= toBlock; start += EVENT_CHUNK_SIZE) {
    const end = Math.min(start + EVENT_CHUNK_SIZE - 1, toBlock);
    const batch = (await factory.queryFilter(filter, start, end)) as EventLog[];
    out.push(...batch);
  }
  return out;
}

function hasEvent(factory: Contract, name: string): boolean {
  return factory.interface.fragments.some((f) => f.type === 'event' && 'name' in f && f.name === name);
}

async function queryVaultEvents(
  factory: Contract,
  type: VaultType,
  fromBlock: number,
  toBlock: number,
  provider: JsonRpcProvider,
): Promise<VaultEntry[]> {
  const eventName = EVENT_FOR_TYPE[type];
  if (!hasEvent(factory, eventName)) return [];
  const events = await queryFilterChunked(factory, factory.filters[eventName](), fromBlock, toBlock);
  const out: VaultEntry[] = [];
  for (const ev of events) {
    const { vault, name, symbol, asset, owner } = ev.args as unknown as {
      vault: string;
      name: string;
      symbol: string;
      asset: string;
      owner: string;
    };
    out.push({
      type,
      address: vault,
      name,
      symbol,
      asset,
      owner,
      version: await readVersion(provider, vault),
      block: ev.blockNumber,
      tx: ev.transactionHash,
    });
  }
  return out;
}

// Vault entries are seeded with the deploy-time owner and version; ownership can move
// afterwards (Ownable2Step) and vaults can be upgraded, so every scan re-reads owner() and
// version() and updates the entry. A failed call keeps the previously recorded value.
async function refreshVaults(provider: JsonRpcProvider, vaults: VaultEntry[]): Promise<number> {
  let changed = 0;
  await Promise.all(
    vaults.map(async (v) => {
      const before = `${v.owner.toLowerCase()} ${v.version}`;
      try {
        const c = new Contract(v.address, OWNER_ABI, provider);
        const current: string = await c.owner();
        if (current.toLowerCase() !== v.owner.toLowerCase()) v.owner = current;
      } catch {
        // keep the previously recorded owner
      }
      v.version = (await readVersion(provider, v.address)) ?? v.version;
      if (`${v.owner.toLowerCase()} ${v.version}` !== before) changed++;
    }),
  );
  return changed;
}

function dedupeByAddress(existing: VaultEntry[], incoming: VaultEntry[]): VaultEntry[] {
  const seen = new Set(existing.map((v) => v.address.toLowerCase()));
  const merged = [...existing];
  for (const v of incoming) {
    const k = v.address.toLowerCase();
    if (!seen.has(k)) {
      seen.add(k);
      merged.push(v);
    }
  }
  merged.sort((a, b) => a.block - b.block);
  return merged;
}

async function processFactory(
  networkName: string,
  config: { url?: string; chainId?: number },
  factoryRef: FactoryRef,
  scanState: ScanState,
): Promise<{ wroteDated: boolean; scanned: boolean }> {
  const tag = `${networkName}/${factoryRef.address.slice(0, 10)}`;
  if (!config.url) {
    console.warn(`[${tag}] no RPC URL configured; skipping`);
    return { wroteDated: false, scanned: false };
  }

  const provider = new JsonRpcProvider(config.url);
  const factory = new Contract(factoryRef.address, factoryRef.abi as never, provider);

  const prev = previousStateForFactory(networkName, factoryRef.address);
  const factoryDeployBlock = factoryRef.deployBlock;

  // Resume from the central scan cursor; fall back to a legacy in-file lastScannedBlock
  // (older release files, one-time migration), else scan fresh from the deploy block.
  const cursor = getCursor(scanState, networkName, factoryRef.address) ?? prev?.lastScannedBlock ?? null;
  const existingVaults = prev?.vaults ?? [];
  const fromBlock = cursor != null ? cursor + 1 : factoryDeployBlock;
  if (cursor == null) console.log(`[${tag}] fresh scan from block ${fromBlock}`);

  const toBlock = await provider.getBlockNumber();
  let newVaults: VaultEntry[] = [];
  if (toBlock >= fromBlock) {
    console.log(`[${tag}] scanning blocks ${fromBlock}..${toBlock}`);
    for (const type of ['Vault', 'WhitelistedVault'] as VaultType[]) {
      const batch = await queryVaultEvents(factory, type, fromBlock, toBlock, provider);
      newVaults = newVaults.concat(batch);
    }
  } else {
    console.log(`[${tag}] head (${toBlock}) < fromBlock (${fromBlock}); nothing to scan`);
  }

  const vaults = dedupeByAddress(existingVaults, newVaults);
  const vaultsChanged = await refreshVaults(provider, vaults);
  if (vaultsChanged > 0) console.log(`[${tag}] owner or version changed on ${vaultsChanged} vault(s)`);

  const tryView = async (method: string): Promise<string> => {
    if (typeof (factory as unknown as Record<string, unknown>)[method] !== 'function') return ZeroAddress;
    try {
      return await (factory as unknown as Record<string, () => Promise<string>>)[method]();
    } catch {
      return ZeroAddress;
    }
  };
  const [vaultImplAddr, whitelistedImplAddr] = await Promise.all([
    tryView('vaultImplementation'),
    tryView('whitelistedVaultImplementation'),
  ]);

  // Impl artifacts only meaningfully tie to the CURRENT factory generation.
  // For historical factories we can't re-derive artifact metadata, so we carry over
  // whatever the prior release file curated (impl deployer/block/tx).
  const networkDir = path.join('deployments', networkName);
  const artifactSafe = (name: string) =>
    factoryRef.isCurrent && fs.existsSync(networkDir) ? readArtifact(networkDir, name) : null;

  const vaultImpls = {
    vault: await buildImplRef(vaultImplAddr, artifactSafe(VAULT_IMPL_NAME), provider, prev?.vaultImpls.vault ?? null),
    whitelisted: await buildImplRef(
      whitelistedImplAddr,
      artifactSafe(WHITELISTED_IMPL_NAME),
      provider,
      prev?.vaultImpls.whitelisted ?? null,
    ),
  };

  const factoryEntry: ContractRef = {
    address: factoryRef.address,
    version: await readVersion(provider, factoryRef.address),
    deployer: factoryRef.deployer,
    block: factoryRef.deployBlock,
    tx: factoryRef.deployTx,
  };

  const factoryTs = await blockTimestamp(provider, factoryDeployBlock);

  const state: Omit<ReleaseManifest, 'network'> = {
    chainId: Number(config.chainId ?? 0),
    releasedAt: factoryTs.iso,
    factory: factoryEntry,
    vaultImpls,
    vaults,
  };

  // The scan cursor always advances; it lives in the central scan-state file so this
  // never dirties the dated release file on a no-op scan.
  setCursor(scanState, networkName, factoryRef.address, toBlock);

  const dir = path.join('releases', networkName);
  fs.mkdirSync(dir, { recursive: true });
  const dated = { network: networkName, ...state };
  const serialized = JSON.stringify(dated, null, 2) + '\n';
  const releaseFile = path.join(dir, `${factoryTs.date}.json`);
  const existing = fs.existsSync(releaseFile) ? fs.readFileSync(releaseFile, 'utf8') : null;
  // Only rewrite the dated file when the release content actually differs. This also
  // performs a one-time migration of files that still carry the old lastScannedBlock.
  const wroteDated = existing !== serialized;
  if (wroteDated) {
    fs.writeFileSync(releaseFile, serialized);
    console.log(`[${tag}] release content changed; wrote ${releaseFile} (cursor -> ${toBlock})`);
  } else {
    console.log(`[${tag}] no release change; ${releaseFile} untouched (cursor -> ${toBlock})`);
  }

  return { wroteDated, scanned: true };
}

task(
  'create-release',
  'Discover every known factory per network (current + historical from prior release files), scan events incrementally, and snapshot state into releases/<network>/<factory-deploy-date>.json.',
).setAction(async function (_args, hre) {
  const single = hre.network.name !== 'hardhat';
  if (hre.network.name === 'localhost') {
    throw new Error(`Refusing to create a release for ephemeral network: ${hre.network.name}`);
  }

  const networks = single
    ? [hre.network.name]
    : fs
        .readdirSync('deployments', { withFileTypes: true })
        .filter((d) => d.isDirectory() && d.name !== 'localhost')
        .map((d) => d.name)
        .sort();

  const scanState = readScanState();
  let anyScanned = false;
  for (const net of networks) {
    const cfg = hre.config.networks[net] as { url?: string; chainId?: number } | undefined;
    const factories = discoverFactories(net);
    if (factories.length === 0) {
      console.log(`[${net}] no factories discovered (no artifact, no prior release file); skipping`);
      continue;
    }
    console.log(`[${net}] discovered ${factories.length} factory(s)`);
    for (const factoryRef of factories) {
      const { scanned } = await processFactory(net, cfg ?? {}, factoryRef, scanState);
      if (scanned) anyScanned = true;
    }
  }

  if (!anyScanned) {
    console.log('No networks scanned; scan-state.json untouched.');
    return;
  }

  fs.mkdirSync('releases', { recursive: true });
  writeScanState(scanState);
  console.log(`releases/scan-state.json regenerated`);
});
