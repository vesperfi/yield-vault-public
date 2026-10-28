import type { HardhatRuntimeEnvironment } from 'hardhat/types';

const CHUNK = 10_000;
const EVENTS = [
  'Upgraded(address)', // ERC-1967, from the vault proxy
  'ImplementationUpdated(address,address)', // factory
  'WhitelistedImplementationUpdated(address,address)', // factory
];

/**
 * First and last block each address emitted an upgrade event in, between `fromBlock` and `toBlock`. A proxy also emits
 * Upgraded when it is created, which is not an upgrade, so blocks before which the address had no code are left out.
 */
export async function upgradeBlocks(
  hre: HardhatRuntimeEnvironment,
  addresses: string[],
  fromBlock: number,
  toBlock: number,
): Promise<Map<string, { first: number; last: number }>> {
  const topics = [EVENTS.map((e) => hre.ethers.id(e))];
  const blocks = new Map<string, { first: number; last: number }>();
  for (let start = fromBlock; start <= toBlock; start += CHUNK) {
    const end = Math.min(start + CHUNK - 1, toBlock);
    for (const log of await hre.ethers.provider.getLogs({
      address: addresses,
      topics,
      fromBlock: start,
      toBlock: end,
    })) {
      if ((await hre.ethers.provider.getCode(log.address, log.blockNumber - 1)) === '0x') continue;
      const key = log.address.toLowerCase();
      const seen = blocks.get(key);
      blocks.set(key, { first: seen?.first ?? log.blockNumber, last: log.blockNumber });
    }
  }
  return blocks;
}
