import { DeployFunction } from 'hardhat-deploy/types';

const WHITELISTED_VAULT = 'WhitelistedYieldVault';
const IMPLEMENTATION_ALIAS = `${WHITELISTED_VAULT}_Implementation`;

const func: DeployFunction = async function (hre) {
    const { deployments, getNamedAccounts } = hre;
    const { deploy, getOrNull, log } = deployments;
    const { deployer } = await getNamedAccounts();

    if (!deployer) {
        throw Error("The 'deployer' named account wasn't set");
    }

    const existingImplementation = await getOrNull(IMPLEMENTATION_ALIAS);
    if (existingImplementation) {
        log(`WhitelistedYieldVault implementation already deployed at: ${existingImplementation.address}`);
        return;
    }

    const deployment = await deploy(IMPLEMENTATION_ALIAS, {
        contract: WHITELISTED_VAULT,
        from: deployer,
        log: true,
        args: [],
    });

    log(`WhitelistedYieldVault implementation deployed at: ${deployment.address}`);
};

func.tags = [WHITELISTED_VAULT];

export default func;
