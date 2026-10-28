import { task } from 'hardhat/config';
import { AbiCoder, Interface, JsonRpcProvider, getAddress } from 'ethers';
import { Etherscan } from '@nomicfoundation/hardhat-verify/etherscan';
import { Blockscout } from '@nomicfoundation/hardhat-verify/blockscout';
import fs from 'fs';
import path from 'path';

// Verifies factory-deployed vault proxies on the network explorer.
//
// Every vault is an OpenZeppelin ERC1967Proxy created by the factory via
// `new ERC1967Proxy(impl, initData)`. Etherscan verifies per address, so a verified
// implementation does nothing for the proxy: each proxy must be verified as
// ERC1967Proxy with its own constructor args. Because the proxies are created inside
// the factory (not via hardhat-deploy), `hardhat verify` can't target them and would
// also fail on the viaIR mismatch (the on-chain factory was built viaIR:false, the
// repo now compiles viaIR:true). So we submit the exact solcInput that hardhat-deploy
// archived for the factory straight to the explorer's standard-json API.
//
// The explorer HTTP/GUID/polling layer is reused from hardhat-verify's Etherscan /
// Blockscout classes (chain-config, api-key and v2-chainid resolution, submit, status).
// What stays custom is the on-chain reconstruction of each proxy's constructor args:
//   - impl: read from the ERC-1967 implementation slot at the vault's creation block
//     (the deploy-time impl, correct even if the vault was later upgraded).
//   - initData: rebuilt from the creation event's (name, symbol, asset, owner). The
//     release file's `owner` is refreshed to the *current* owner by create-release, so
//     it can't be trusted for initData; the event carries the deploy-time value.

const DATE_FILE = /^(\d{4}-\d{2}-\d{2})\.json$/;
const FACTORY_NAME = 'YieldVaultFactory';
const ERC1967_IMPL_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const PROXY_CONTRACT_NAME = '@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy';
const INIT_IFACE = new Interface(['function initialize(string,string,address,address)']);
// Spacer between the isVerified pre-check and the submission (explorer rate limits).
const PRE_SUBMIT_DELAY_MS = 1000;
// Wait before the first status check; the explorer needs time to compile the submission.
const STATUS_CHECK_DELAY_MS = 3000;

type VaultType = 'Vault' | 'WhitelistedVault';

interface VaultEntry {
  type: VaultType;
  address: string;
  name: string;
  symbol: string;
  asset: string;
  owner: string;
  block: number;
  tx: string;
}

interface ReleaseManifest {
  factory: { address: string };
  vaultImpls: {
    vault: { address: string } | null;
    whitelisted: { address: string } | null;
  };
  vaults: VaultEntry[];
}

interface LoadedVault extends VaultEntry {
  factory: string;
  implFallback?: string;
}

interface CompilerInfo {
  factory: string; // lowercased address
  solcInput: string; // raw standard-json string
  compilerVersion: string; // e.g. v0.8.30+commit.73712a01
}

// The subset of the hardhat-verify Etherscan/Blockscout response we consume.
interface VerifyResponse {
  message: string;
  isSuccess(): boolean;
  isAlreadyVerified(): boolean;
}

// Normalizes over hardhat-verify's Etherscan and Blockscout providers (Blockscout's
// verify() has no constructor-args parameter; harmless here since these proxies match
// on runtime bytecode and ignore constructor args anyway).
interface Verifier {
  kind: 'etherscan' | 'blockscout';
  isVerified(address: string): Promise<boolean>;
  verify(
    address: string,
    sourceCode: string,
    contractName: string,
    compilerVersion: string,
    ctorArgs: string,
  ): Promise<VerifyResponse>;
  getVerificationStatus(guid: string): Promise<VerifyResponse>;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function listReleaseFiles(network: string, releaseFilter?: string): string[] {
  const dir = path.join('releases', network);
  if (!fs.existsSync(dir)) return [];
  let files = fs.readdirSync(dir).filter((f) => DATE_FILE.test(f));
  if (releaseFilter) {
    const wanted = releaseFilter.endsWith('.json') ? releaseFilter : `${releaseFilter}.json`;
    files = files.filter((f) => f === wanted);
  }
  return files.map((f) => path.join(dir, f)).sort();
}

// Gather every vault across the network's release files (deduped by address), tagging
// each with the factory that deployed it and a fallback impl (the release's current
// impl for that type) in case the historical storage read is unavailable.
function loadVaults(network: string, releaseFilter?: string, vaultFilter?: string): LoadedVault[] {
  const out: LoadedVault[] = [];
  const seen = new Set<string>();
  for (const file of listReleaseFiles(network, releaseFilter)) {
    const m: ReleaseManifest = JSON.parse(fs.readFileSync(file, 'utf8'));
    const implByType: Record<VaultType, string | undefined> = {
      Vault: m.vaultImpls?.vault?.address,
      WhitelistedVault: m.vaultImpls?.whitelisted?.address,
    };
    for (const v of m.vaults ?? []) {
      const k = v.address.toLowerCase();
      if (seen.has(k)) continue;
      if (vaultFilter && k !== vaultFilter.toLowerCase()) continue;
      seen.add(k);
      out.push({ ...v, factory: m.factory.address, implFallback: implByType[v.type] });
    }
  }
  return out;
}

// The solcInput + compiler version that produced the current on-chain factory (and thus
// the proxy bytecode it deploys). Keyed by the current factory address; vaults deployed
// by a different (historical) factory are skipped unless its artifact is present too.
function loadCompiler(network: string): CompilerInfo | null {
  const artifactFile = path.join('deployments', network, `${FACTORY_NAME}.json`);
  if (!fs.existsSync(artifactFile)) return null;
  const artifact = JSON.parse(fs.readFileSync(artifactFile, 'utf8'));
  const solcFile = path.join('deployments', network, 'solcInputs', `${artifact.solcInputHash}.json`);
  if (!fs.existsSync(solcFile)) return null;
  return {
    factory: artifact.address.toLowerCase(),
    solcInput: fs.readFileSync(solcFile, 'utf8'),
    compilerVersion: `v${JSON.parse(artifact.metadata).compiler.version}`,
  };
}

function factoryAbi(network: string): Interface {
  const artifact = JSON.parse(fs.readFileSync(path.join('deployments', network, `${FACTORY_NAME}.json`), 'utf8'));
  return new Interface(artifact.abi);
}

// Build a verifier from hardhat-verify, honoring the etherscan/blockscout `enabled`
// toggles in hardhat.config (same selection the built-in verify task uses).
async function resolveVerifier(hre: import('hardhat/types').HardhatRuntimeEnvironment): Promise<Verifier> {
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const cfg = hre.config as any;
  const { name, provider } = hre.network;
  if (cfg.etherscan?.enabled) {
    const chainConfig = await Etherscan.getCurrentChainConfig(name, provider, cfg.etherscan.customChains ?? []);
    const es = Etherscan.fromChainConfig(cfg.etherscan.apiKey, chainConfig);
    return {
      kind: 'etherscan',
      isVerified: (a) => es.isVerified(a),
      verify: (a, s, c, v, args) => es.verify(a, s, c, v, args),
      getVerificationStatus: (g) => es.getVerificationStatus(g),
    };
  }
  if (cfg.blockscout?.enabled) {
    const chainConfig = await Blockscout.getCurrentChainConfig(name, provider, cfg.blockscout.customChains ?? []);
    const bs = Blockscout.fromChainConfig(chainConfig);
    return {
      kind: 'blockscout',
      isVerified: (a) => bs.isVerified(a),
      verify: (a, s, c, v) => bs.verify(a, s, c, v),
      getVerificationStatus: (g) => bs.getVerificationStatus(g),
    };
  }
  throw new Error('Neither etherscan nor blockscout is enabled in hardhat.config');
}

// Rebuild the exact ERC1967Proxy constructor args (impl, initData) from chain state.
async function buildConstructorArgs(
  provider: JsonRpcProvider,
  iface: Interface,
  vault: LoadedVault,
): Promise<{ impl: string; constructorArgs: string; source: string }> {
  // Deploy-time implementation: the ERC-1967 slot as it stood at the creation block.
  let impl: string | null = null;
  let source = 'storage@createBlock';
  try {
    const raw = await provider.getStorage(vault.address, ERC1967_IMPL_SLOT, vault.block);
    const candidate = getAddress('0x' + raw.slice(-40));
    if (candidate !== '0x0000000000000000000000000000000000000000') impl = candidate;
  } catch {
    // archive node may be unavailable; fall through to the release-file impl
  }
  if (!impl && vault.implFallback) {
    impl = getAddress(vault.implFallback);
    source = 'release vaultImpls (fallback)';
  }
  if (!impl) throw new Error('could not resolve implementation address');

  // Deploy-time initialize params: decode the factory's creation event for this vault.
  const receipt = await provider.getTransactionReceipt(vault.tx);
  if (!receipt) throw new Error(`creation tx receipt not found: ${vault.tx}`);
  let params: { name: string; symbol: string; asset: string; owner: string } | null = null;
  for (const log of receipt.logs) {
    if (log.address.toLowerCase() !== vault.factory.toLowerCase()) continue;
    let parsed;
    try {
      parsed = iface.parseLog({ topics: [...log.topics], data: log.data });
    } catch {
      continue;
    }
    if (!parsed) continue;
    const a = parsed.args as unknown as { vault?: string; name: string; symbol: string; asset: string; owner: string };
    if (a.vault && a.vault.toLowerCase() === vault.address.toLowerCase()) {
      params = { name: a.name, symbol: a.symbol, asset: a.asset, owner: a.owner };
      break;
    }
  }
  if (!params) throw new Error(`creation event for ${vault.address} not found in tx ${vault.tx}`);

  const initData = INIT_IFACE.encodeFunctionData('initialize', [
    params.name,
    params.symbol,
    params.asset,
    params.owner,
  ]);
  const encoded = AbiCoder.defaultAbiCoder().encode(['address', 'bytes'], [impl, initData]);
  return { impl, constructorArgs: encoded.slice(2), source };
}

task('verify-vaults', 'Verify factory-deployed vault proxies (ERC1967Proxy) on the network explorer')
  .addOptionalParam('release', 'Only this release file (date, e.g. 2026-02-07, or filename); default: all')
  .addOptionalParam('vault', 'Only this vault address')
  .addOptionalParam('delay', 'Milliseconds to sleep between vaults (rate limiting)', '5000')
  .addFlag('dryRun', 'Print the reconstructed args without submitting')
  .setAction(async (args, hre) => {
    const network = hre.network.name;
    if (network === 'hardhat' || network === 'localhost') {
      throw new Error(`Refusing to verify against ephemeral network: ${network}`);
    }

    const delay = Number(args.delay);

    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const cfg = hre.config.networks[network] as any;
    if (!cfg?.url) throw new Error(`No RPC url configured for network ${network}`);
    const provider = new JsonRpcProvider(cfg.url);
    const iface = factoryAbi(network);

    const compiler = loadCompiler(network);
    if (!compiler) throw new Error(`No factory artifact/solcInput found under deployments/${network}`);

    const vaults = loadVaults(network, args.release, args.vault);
    if (vaults.length === 0) {
      console.log('No vaults found to verify (check --release/--vault filters).');
      return;
    }

    const verifier = args.dryRun ? null : await resolveVerifier(hre);
    console.log(
      `[verify-vaults] network=${network} vaults=${vaults.length} ` +
        `explorer=${verifier?.kind ?? 'dry-run'} delay=${delay}ms`,
    );

    let verified = 0;
    let skipped = 0;
    let failed = 0;

    for (let i = 0; i < vaults.length; i++) {
      const v = vaults[i];
      const tag = `${i + 1}/${vaults.length} ${v.address} (${v.type} ${v.symbol})`;
      if (i > 0) await sleep(delay); // rate limiting between vaults

      if (v.factory.toLowerCase() !== compiler.factory) {
        console.log(`[skip] ${tag}: deployed by factory ${v.factory} (no matching solcInput); skipping`);
        skipped++;
        continue;
      }

      let built;
      try {
        built = await buildConstructorArgs(provider, iface, v);
      } catch (e) {
        console.log(`[fail] ${tag}: ${(e as Error).message}`);
        failed++;
        continue;
      }

      if (args.dryRun) {
        console.log(
          `[dry]  ${tag}\n       impl=${built.impl} (${built.source})\n       ctorArgs=0x${built.constructorArgs}`,
        );
        continue;
      }

      const ex = verifier!;
      try {
        if (await ex.isVerified(v.address)) {
          console.log(`[skip] ${tag}: already verified`);
          skipped++;
          continue;
        }
        await sleep(PRE_SUBMIT_DELAY_MS);

        const resp = await ex.verify(
          v.address,
          compiler.solcInput,
          PROXY_CONTRACT_NAME,
          compiler.compilerVersion,
          built.constructorArgs,
        );

        await sleep(STATUS_CHECK_DELAY_MS);
        const status = await ex.getVerificationStatus(resp.message);

        if (status.isSuccess() || status.isAlreadyVerified()) {
          console.log(`[ok]   ${tag}: ${status.message}`);
          verified++;
        } else {
          console.log(`[fail] ${tag}: ${status.message}`);
          failed++;
        }
      } catch (e) {
        // hardhat-verify throws ContractAlreadyVerifiedError when it's already done.
        const msg = (e as Error).message ?? String(e);
        if (/already verified/i.test(msg)) {
          console.log(`[skip] ${tag}: already verified`);
          skipped++;
        } else {
          console.log(`[fail] ${tag}: ${msg}`);
          failed++;
        }
      }
    }

    console.log(`[verify-vaults] done: ${verified} verified, ${skipped} skipped, ${failed} failed`);
  });
