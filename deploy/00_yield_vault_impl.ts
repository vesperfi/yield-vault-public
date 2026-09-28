import { DeployFunction } from 'hardhat-deploy/types';

const YIELD_VAULT = 'YieldVault';
const IMPLEMENTATION_ALIAS = `${YIELD_VAULT}_Implementation`;

const func: DeployFunction = async function (hre) {
    const { deployments, getNamedAccounts } = hre;
    const { deploy, log } = deployments;
    const { deployer } = await getNamedAccounts();

    if (!deployer) {
        throw Error("The 'deployer' named account wasn't set");
    }

    const deployment = await deploy(IMPLEMENTATION_ALIAS, {
        contract: YIELD_VAULT,
        from: deployer,
        log: true,
        args: [],
    });

    log(`YieldVault implementation deployed at: ${deployment.address}`);
};

func.tags = [YIELD_VAULT];

export default func;
