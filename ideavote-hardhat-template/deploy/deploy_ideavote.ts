import { DeployFunction } from "hardhat-deploy/types";
import { HardhatRuntimeEnvironment } from "hardhat/types";

const func: DeployFunction = async function (hre: HardhatRuntimeEnvironment) {
  const { deployer } = await hre.getNamedAccounts();
  const { deploy, log } = hre.deployments;

  const epochDurationSeconds = 7 * 24 * 60 * 60; // 7 days
  const topN = 10; // keep small

  const d = await deploy("IdeaVoteRegistry", {
    from: deployer,
    args: [epochDurationSeconds, topN],
    log: true,
  });

  log(`IdeaVoteRegistry deployed at ${d.address}`);
};

export default func;
func.id = "deploy_ideavote";
func.tags = ["IdeaVoteRegistry"];



