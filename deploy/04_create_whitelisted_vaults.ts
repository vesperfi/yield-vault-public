import { DeployFunction } from 'hardhat-deploy/types';
import { createVaultsFromConfig } from '../helpers/create-vaults-from-config';

const TAG = 'WhitelistedVaults';

const func: DeployFunction = async function (hre) {
  await createVaultsFromConfig(hre, {
    factoryMethod: 'createWhitelistedVault',
    eventName: 'WhitelistedVaultCreated',
    configFile: 'whitelisted-vaults.json',
    label: 'WhitelistedVault',
  });
};

func.tags = [TAG];

export default func;
