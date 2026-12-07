// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import { Script } from "forge-std/Script.sol";
import { TransitDeployLib } from "script/base/TransitDeployLib.sol";

/**
 * @title Deploy
 * @notice Deploys and wires Transit Terminal on the chain of --rpc-url, from deploy/config/<chainId>.toml and
 * deploy/config/hub.toml: the hub if this chain is the hub chain in deploy/config/hub.toml, a spoke otherwise. Writes
 * deploy/<chainId>.json, and on the hub deploy/hub.json. A spoke is peered to the hub recorded in deploy/hub.json and
 * deploy/<hubChainId>.json, so the hub deploys first. A spoke deploy hands ADMIN to the multisig before it ends; on the
 * hub the deployer keeps ADMIN until FinalizeHub peers the spokes and hands it off.
 */
contract Deploy is Script {

    function run() external {
        string memory dir = TransitDeployLib.DEPLOY_DIR;
        TransitDeployLib.HubConfig memory hubConfig = TransitDeployLib.readHubConfig(dir);
        TransitDeployLib.validateHubConfig(hubConfig);
        TransitDeployLib.ChainConfig memory chainConfig = TransitDeployLib.readChainConfig(dir, block.chainid);
        TransitDeployLib.ChainConfig memory hubChainConfig =
            block.chainid == hubConfig.chainId ? chainConfig : TransitDeployLib.readChainConfig(dir, hubConfig.chainId);
        deploy(dir, hubConfig, chainConfig, hubChainConfig);
    }

    /// @notice Deploys this chain from its config and writes the artifacts under dir. hubChainConfig is the hub chain's
    /// config, which a spoke peers to. hubDeployment is empty on a spoke.
    function deploy(
        string memory dir,
        TransitDeployLib.HubConfig memory hubConfig,
        TransitDeployLib.ChainConfig memory chainConfig,
        TransitDeployLib.ChainConfig memory hubChainConfig
    )
        public
        returns (
            TransitDeployLib.ChainDeployment memory chainDeployment,
            TransitDeployLib.HubDeployment memory hubDeployment
        )
    {
        TransitDeployLib.validateHubConfig(hubConfig);
        TransitDeployLib.requireNoArtifact(dir);
        TransitDeployLib.validateChainConfig(chainConfig);

        if (block.chainid == hubConfig.chainId) {
            (chainDeployment, hubDeployment) = _deployHub(dir, chainConfig, hubConfig);
        } else {
            TransitDeployLib.validateChainConfig(hubChainConfig);
            chainDeployment = _deploySpoke(dir, chainConfig, hubConfig, hubChainConfig);
        }
    }

    function _deployHub(
        string memory dir,
        TransitDeployLib.ChainConfig memory chainConfig,
        TransitDeployLib.HubConfig memory hubConfig
    )
        private
        returns (
            TransitDeployLib.ChainDeployment memory chainDeployment,
            TransitDeployLib.HubDeployment memory hubDeployment
        )
    {
        TransitDeployLib.requireNoHubArtifact(dir);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        (chainDeployment, hubDeployment) = TransitDeployLib.deployHub(chainConfig, hubConfig, deployer);
        vm.stopBroadcast();

        if (TransitDeployLib.shouldWriteArtifact()) {
            TransitDeployLib.writeChainArtifact(dir, chainDeployment);
            TransitDeployLib.writeHubArtifact(dir, hubDeployment);
        }
    }

    function _deploySpoke(
        string memory dir,
        TransitDeployLib.ChainConfig memory chainConfig,
        TransitDeployLib.HubConfig memory hubConfig,
        TransitDeployLib.ChainConfig memory hubChainConfig
    )
        private
        returns (TransitDeployLib.ChainDeployment memory chainDeployment)
    {
        require(TransitDeployLib.isHubChain(dir, hubConfig.chainId), "deployment: no hub artifact");
        TransitDeployLib.requireAdminMultisigHasCode(chainConfig.adminMultisig);
        address hubMessagingAdapter =
            address(TransitDeployLib.readChainDeployment(dir, hubConfig.chainId).messagingAdapter);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        chainDeployment =
            TransitDeployLib.deploySpoke(chainConfig, hubConfig, hubChainConfig, hubMessagingAdapter, deployer);
        TransitDeployLib.handOffAdmin(chainDeployment, deployer);
        vm.stopBroadcast();

        if (TransitDeployLib.shouldWriteArtifact()) TransitDeployLib.writeChainArtifact(dir, chainDeployment);
    }

}
