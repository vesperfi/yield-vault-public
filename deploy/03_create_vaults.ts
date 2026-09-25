import { DeployFunction } from 'hardhat-deploy/types';
import { createVaultsFromConfig } from '../helpers/create-vaults-from-config';

const TAG = 'Vaults';

const func: DeployFunction = async function (hre) {
  await createVaultsFromConfig(hre, {
    factoryMethod: 'createVault',
    eventName: 'VaultCreated',
    configFile: 'vaults.json',
    label: 'Vault',
  });
};

func.tags = [TAG];

export default func;
