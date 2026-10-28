import type { HardhatRuntimeEnvironment } from 'hardhat/types';

export type Hex = `0x${string}`;
export type VaultType = 'Vault' | 'WhitelistedVault';

export const TARGET_VERSION = '1.3.0';
export const SOURCE_VERSION = '1.0.0';
export const ERC1967_IMPL_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';

/** Contract name, deploy tag and `vaultType()` preimage are the same string for each type. */
export const CONTRACT_NAME: Record<VaultType, string> = {
  Vault: 'YieldVault',
  WhitelistedVault: 'WhitelistedYieldVault',
};
export const IMPLEMENTATION_ALIAS: Record<VaultType, string> = {
  Vault: 'YieldVault_Implementation',
  WhitelistedVault: 'WhitelistedYieldVault_Implementation',
};

/**
 * The vault's type from its current implementation, cross-checked against whether it answers `isWhitelisted`.
 * Returns undefined for an implementation that isn't in any release. Only a revert counts as "not whitelisted";
 * RPC failures are rethrown so a whitelisted vault can never be mistaken for a plain one.
 */
export async function detectVaultType(
  hre: HardhatRuntimeEnvironment,
  address: string,
  known: Map<string, VaultType>,
): Promise<VaultType | undefined> {
  const fromImplementation = known.get((await implementationOf(hre, address)).toLowerCase());
  if (!fromImplementation) return undefined;

  const vault = await hre.ethers.getContractAt('WhitelistedYieldVault', address);
  let answersWhitelist: boolean;
  try {
    await vault.isWhitelisted(hre.ethers.ZeroAddress);
    answersWhitelist = true;
  } catch (error) {
    if (!isRevert(error)) throw error;
    answersWhitelist = false;
  }
  if (answersWhitelist !== (fromImplementation === 'WhitelistedVault')) {
    throw new Error(`${address}: implementation says ${fromImplementation} but isWhitelisted disagrees`);
  }
  return fromImplementation;
}

/**
 * A revert as reported by ethers (CALL_EXCEPTION), a JSON-RPC node (code 3) or Hardhat in-process (revert data
 * attached). Transport failures such as rate limits or timeouts carry none of these.
 */
export function isRevert(error: unknown): boolean {
  const { code, data } = error as { code?: unknown; data?: unknown };
  return code === 'CALL_EXCEPTION' || code === 3 || typeof data === 'string';
}

export async function implementationOf(
  hre: HardhatRuntimeEnvironment,
  proxy: string,
  blockTag?: number,
): Promise<string> {
  const slot = await hre.ethers.provider.getStorage(proxy, ERC1967_IMPL_SLOT, blockTag);
  return hre.ethers.getAddress(`0x${slot.slice(-40)}`);
}
