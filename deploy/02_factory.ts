import { DeployFunction } from 'hardhat-deploy/types';

const YIELD_VAULT_FACTORY = 'YieldVaultFactory';
const YIELD_VAULT = 'YieldVault';
const WHITELISTED_VAULT = 'WhitelistedYieldVault';

const YIELD_VAULT_IMPL_ALIAS = `${YIELD_VAULT}_Implementation`;
const WHITELISTED_IMPL_ALIAS = `${WHITELISTED_VAULT}_Implementation`;
const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000';

const func: DeployFunction = async function (hre) {
    const { deployments, getNamedAccounts } = hre;
    const { deploy, get, getOrNull, log } = deployments;
    const { deployer } = await getNamedAccounts();

    if (!deployer) {
        throw Error("The 'deployer' named account wasn't set");
    }

    const implementationDeployment = await get(YIELD_VAULT_IMPL_ALIAS);
    const implementationAddress = implementationDeployment.address;
    log(`Using YieldVault implementation at: ${implementationAddress}`);

    const whitelistedDeployment = await getOrNull(WHITELISTED_IMPL_ALIAS);
    if (whitelistedDeployment) {
        log(`Detected WhitelistedYieldVault implementation at: ${whitelistedDeployment.address}`);
    } else {
        log('No WhitelistedYieldVault implementation found; factory will be deployed without setting it.');
    }

    const factoryDeployment = await deploy(YIELD_VAULT_FACTORY, {
        contract: YIELD_VAULT_FACTORY,
        from: deployer,
        log: true,
        args: [implementationAddress, whitelistedDeployment?.address ?? ZERO_ADDRESS, deployer],
    });

    log(`YieldVaultFactory deployed at: ${factoryDeployment.address}`);
};

func.dependencies = [YIELD_VAULT, WHITELISTED_VAULT];
func.tags = [YIELD_VAULT_FACTORY];

export default func;
