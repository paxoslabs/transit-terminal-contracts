// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import { Script } from "forge-std/Script.sol";
import { Roles } from "src/helpers/Roles.sol";
import { TransitDeployLib } from "script/base/TransitDeployLib.sol";

/**
 * @title FinalizeHub
 * @notice On the hub, once every spoke is deployed: peers the hub's adapter to each spoke configured under
 * deploy/config/, then grants ADMIN to the multisig with the admin delay and renounces the signer's ADMIN. Reads the
 * hub's and each spoke's artifact and config. Spoke deploys hand off ADMIN themselves.
 */
contract FinalizeHub is Script {

    function run() external {
        string memory dir = TransitDeployLib.DEPLOY_DIR;
        uint64[] memory spokeIds = TransitDeployLib.spokeChainIds(dir, block.chainid);
        TransitDeployLib.ChainConfig[] memory spokeConfigs = new TransitDeployLib.ChainConfig[](spokeIds.length);
        for (uint256 i; i < spokeIds.length; i++) {
            spokeConfigs[i] = TransitDeployLib.readChainConfig(dir, spokeIds[i]);
        }
        finalize(dir, TransitDeployLib.readChainConfig(dir, block.chainid), spokeIds, spokeConfigs);
    }

    /// @notice Peers the hub to each spoke, using its config and its artifact under dir, sets the hub's finality for
    /// messages to each spoke from hubChainConfig, then hands off ADMIN.
    function finalize(
        string memory dir,
        TransitDeployLib.ChainConfig memory hubChainConfig,
        uint64[] memory spokeIds,
        TransitDeployLib.ChainConfig[] memory spokeConfigs
    )
        public
    {
        TransitDeployLib.ChainDeployment memory hubChainDeployment =
            TransitDeployLib.readChainDeployment(dir, block.chainid);
        require(hubChainDeployment.chainId == hubChainDeployment.hubChainId, "finalize: not the hub chain");
        TransitDeployLib.requireAdminMultisigHasCode(hubChainDeployment.adminMultisig);

        address[] memory spokeAdapters = new address[](spokeIds.length);
        for (uint256 i; i < spokeIds.length; i++) {
            require(
                vm.exists(TransitDeployLib.artifactPath(dir, spokeIds[i])),
                string.concat("finalize: spoke ", vm.toString(spokeIds[i]), " is not deployed")
            );
            TransitDeployLib.ChainDeployment memory spokeDeployment =
                TransitDeployLib.readChainDeployment(dir, spokeIds[i]);
            require(
                spokeDeployment.hubChainId == hubChainDeployment.chainId,
                string.concat("finalize: spoke ", vm.toString(spokeIds[i]), " is peered to another hub")
            );
            TransitDeployLib.validateChainConfig(spokeConfigs[i]);
            spokeAdapters[i] = address(spokeDeployment.messagingAdapter);
        }

        vm.startBroadcast();
        (, address signer,) = vm.readCallers();
        (bool isAdmin, uint32 signerDelay) = hubChainDeployment.accessManager.hasRole(Roles.ADMIN, signer);
        require(isAdmin, "finalize: signer lacks ADMIN");
        require(signerDelay == 0, "finalize: signer's ADMIN has an execution delay");
        for (uint256 i; i < spokeIds.length; i++) {
            TransitDeployLib.setPeer(
                hubChainDeployment.messagingAdapter, spokeIds[i], spokeConfigs[i], spokeAdapters[i]
            );
            hubChainDeployment.messagingAdapter.setRequestedFinality(spokeIds[i], hubChainConfig.finality);
        }
        TransitDeployLib.handOffAdmin(hubChainDeployment, signer);
        vm.stopBroadcast();
    }

}
