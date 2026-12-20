// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import { stdJson } from "forge-std/StdJson.sol";
import { stdToml } from "forge-std/StdToml.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";
import { AccessManager } from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import { AddressFreezeList } from "src/AddressFreezeList.sol";
import { Depot } from "src/depot/Depot.sol";
import { Turnstile } from "src/turnstile/Turnstile.sol";
import { HubWarehouseConductor } from "src/conductor/HubWarehouseConductor.sol";
import { UserConductor } from "src/conductor/UserConductor.sol";
import { SwapConductor } from "src/conductor/SwapConductor.sol";
import { SpotSwapConductor } from "src/conductor/SpotSwapConductor.sol";
import { DelayedSettlementSwapConductor } from "src/conductor/DelayedSettlementSwapConductor.sol";
import { MessagingAdapter } from "src/messaging/MessagingAdapter.sol";
import { CCIPMessagingAdapter } from "src/messaging/CCIPMessagingAdapter.sol";
import { FinalityCodec } from "@chainlink/contracts-ccip/libraries/FinalityCodec.sol";
import { TransitAddressLib } from "src/helpers/TransitAddressLib.sol";
import { Roles } from "src/helpers/Roles.sol";

/**
 * @title TransitDeployLib
 * @notice Deployment, wiring and access control for Transit Terminal hub and spoke chains, shared by the scripts.
 * Under a deploy directory (DEPLOY_DIR in production), each chain's config is read from config/<chainId>.toml, the hub
 * config shared by every chain from config/hub.toml, and artifacts are written to <chainId>.json and hub.json.
 */
library TransitDeployLib {

    using stdToml for string;

    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice One chain's config, hub or spoke, from config/<chainId>.toml. The CCIP selector and gas bounds describe
    /// messages to this chain, and are set on each peer's entry for it. finality is the FinalityCodec-encoded finality
    /// that messages sent from this chain wait for.
    struct ChainConfig {
        address adminMultisig;
        uint32 adminDelay;
        address vault;
        address ccipRouter;
        uint64 ccipSelector;
        uint64 messageGasLimit;
        uint64 minimumMessageGas;
        bytes4 finality;
        address pauser;
        address solver;
        address[] assets;
    }

    /// @notice The hub's config, shared by every chain's deploy, from config/hub.toml. The freeze manager and
    /// recipients are used, and checked, only by the hub deploy.
    struct HubConfig {
        uint64 chainId;
        address freezeManager;
        address surplusRecipient;
        address penaltyRecipient;
    }

    /// @notice One chain's deployment, hub or spoke, as recorded in deploy/<chainId>.json.
    struct ChainDeployment {
        uint64 chainId;
        uint64 hubChainId;
        address deployer;
        address adminMultisig;
        uint32 adminDelay;
        AccessManager accessManager;
        Turnstile turnstile;
        CCIPMessagingAdapter messagingAdapter;
    }

    /// @notice The hub-only deployment, as recorded in deploy/hub.json.
    struct HubDeployment {
        uint64 chainId;
        AddressFreezeList addressFreezeList;
        Depot depot;
        HubWarehouseConductor hubWarehouseConductor;
        UserConductor userConductor;
        SpotSwapConductor spotSwapConductor;
        DelayedSettlementSwapConductor delayedSettlementSwapConductor;
    }

    /// @notice Selectors of a target mapped to one role.
    struct FunctionRole {
        address target;
        bytes4[] selectors;
        uint64 role;
    }

    /// @notice Role granted to an account with an execution delay.
    struct RoleGrant {
        uint64 role;
        address account;
        uint32 executionDelay;
    }

    /// @notice Selectors of a target.
    struct TargetSelectors {
        address target;
        bytes4[] selectors;
    }

    string internal constant DEPLOY_DIR = "deploy";

    // ========================================= DEPLOY =========================================

    /// @notice Deploys and wires the hub. Peers to spokes are configured outside this function.
    function deployHub(
        ChainConfig memory chainConfig,
        HubConfig memory hubConfig,
        address deployer
    )
        internal
        returns (ChainDeployment memory chainDeployment, HubDeployment memory hubDeployment)
    {
        require(block.chainid == hubConfig.chainId, "deployment: not the hub chain");
        require(hubConfig.freezeManager != address(0), "config: freeze_manager is zero");
        require(hubConfig.surplusRecipient != address(0), "config: surplus_recipient is zero");
        require(hubConfig.penaltyRecipient != address(0), "config: penalty_recipient is zero");
        chainDeployment = _deployChain(chainConfig, hubConfig.chainId, deployer);
        address authority = address(chainDeployment.accessManager);
        address turnstile = address(chainDeployment.turnstile);
        bytes28 surplusRecipient = TransitAddressLib.formatTransitAddress(hubConfig.chainId, hubConfig.surplusRecipient);

        hubDeployment.chainId = hubConfig.chainId;
        hubDeployment.addressFreezeList = new AddressFreezeList(authority);
        hubDeployment.depot = new Depot(authority, hubDeployment.addressFreezeList);
        hubDeployment.hubWarehouseConductor =
            new HubWarehouseConductor(authority, address(hubDeployment.depot), turnstile);
        hubDeployment.userConductor = new UserConductor(address(hubDeployment.depot), turnstile);
        hubDeployment.spotSwapConductor =
            new SpotSwapConductor(authority, address(hubDeployment.depot), surplusRecipient, turnstile);
        hubDeployment.delayedSettlementSwapConductor = new DelayedSettlementSwapConductor(
            authority,
            address(hubDeployment.depot),
            surplusRecipient,
            TransitAddressLib.formatTransitAddress(hubConfig.chainId, hubConfig.penaltyRecipient),
            turnstile
        );

        chainDeployment.turnstile.setHubWarehouseConductor(address(hubDeployment.hubWarehouseConductor));
        TargetSelectors[] memory targets = routables(hubDeployment);
        for (uint256 i; i < targets.length; i++) {
            chainDeployment.turnstile.setRoutable(targets[i].target, targets[i].selectors, true);
        }

        _applyAccess(
            chainDeployment.accessManager,
            hubFunctionRoles(hubDeployment),
            hubRoleGrants(hubConfig, chainDeployment, hubDeployment)
        );
    }

    /// @notice Deploys and wires a spoke, and peers its adapter to the hub's.
    function deploySpoke(
        ChainConfig memory chainConfig,
        HubConfig memory hubConfig,
        ChainConfig memory hubChainConfig,
        address hubMessagingAdapter,
        address deployer
    )
        internal
        returns (ChainDeployment memory chainDeployment)
    {
        require(block.chainid != hubConfig.chainId, "deployment: on the hub chain");
        chainDeployment = _deployChain(chainConfig, hubConfig.chainId, deployer);

        setPeer(chainDeployment.messagingAdapter, hubConfig.chainId, hubChainConfig, hubMessagingAdapter);
        chainDeployment.messagingAdapter.setRequestedFinality(hubConfig.chainId, chainConfig.finality);
    }

    /// @notice Peers adapter to the adapter of chain remoteChainId, with the remote chain's CCIP selector and the gas
    /// bounds for messages to it, allowing messages both ways.
    function setPeer(
        CCIPMessagingAdapter adapter,
        uint64 remoteChainId,
        ChainConfig memory remote,
        address remoteAdapter
    )
        internal
    {
        adapter.setPeer(
            remoteChainId,
            bytes32(uint256(uint160(remoteAdapter))),
            remote.ccipSelector,
            remote.messageGasLimit,
            remote.minimumMessageGas,
            true,
            true
        );
    }

    /// @notice Grants the multisig ADMIN with the admin delay and renounces ADMIN for signer, which must be the caller.
    function handOffAdmin(ChainDeployment memory chainDeployment, address signer) internal {
        chainDeployment.accessManager.grantRole(Roles.ADMIN, chainDeployment.adminMultisig, chainDeployment.adminDelay);
        chainDeployment.accessManager.renounceRole(Roles.ADMIN, signer);
    }

    function requireAdminMultisigHasCode(address adminMultisig) internal view {
        require(adminMultisig.code.length != 0, "handoff: adminMultisig has no code");
    }

    /// @dev Deploys, wires and sets access for the contracts every chain has.
    function _deployChain(
        ChainConfig memory chainConfig,
        uint64 hubChainId,
        address deployer
    )
        private
        returns (ChainDeployment memory chainDeployment)
    {
        chainDeployment.chainId = uint64(block.chainid);
        chainDeployment.hubChainId = hubChainId;
        chainDeployment.deployer = deployer;
        chainDeployment.adminMultisig = chainConfig.adminMultisig;
        chainDeployment.adminDelay = chainConfig.adminDelay;
        chainDeployment.accessManager = new AccessManager(deployer);
        chainDeployment.turnstile = new Turnstile(address(chainDeployment.accessManager), chainConfig.vault);
        chainDeployment.messagingAdapter = new CCIPMessagingAdapter(
            address(chainDeployment.accessManager),
            address(chainDeployment.turnstile),
            hubChainId,
            chainConfig.ccipRouter
        );

        chainDeployment.turnstile.setMessagingAdapter(address(chainDeployment.messagingAdapter));
        chainDeployment.turnstile.setAssetWhitelisted(chainConfig.assets, true);

        _applyAccess(
            chainDeployment.accessManager,
            chainFunctionRoles(chainDeployment),
            chainRoleGrants(chainConfig, chainDeployment)
        );
    }

    function _applyAccess(
        AccessManager manager,
        FunctionRole[] memory functionRoles,
        RoleGrant[] memory grants
    )
        private
    {
        for (uint256 i; i < functionRoles.length; i++) {
            manager.setTargetFunctionRole(functionRoles[i].target, functionRoles[i].selectors, functionRoles[i].role);
        }
        for (uint256 i; i < grants.length; i++) {
            manager.grantRole(grants[i].role, grants[i].account, grants[i].executionDelay);
        }
    }

    // ========================================= ACCESS =========================================

    /// @notice Restricted functions mapped to a role other than ADMIN on every chain, hub included.
    function chainFunctionRoles(ChainDeployment memory chainDeployment)
        internal
        pure
        returns (FunctionRole[] memory roles)
    {
        address turnstile = address(chainDeployment.turnstile);
        roles = new FunctionRole[](5);
        roles[0] = FunctionRole(turnstile, _sels(Turnstile.pause.selector), Roles.PAUSER);
        bytes4[] memory fastAdminSels = new bytes4[](2);
        fastAdminSels[0] = Turnstile.unpause.selector;
        fastAdminSels[1] = Turnstile.blockMessage.selector;
        roles[1] = FunctionRole(turnstile, fastAdminSels, Roles.FAST_ADMIN);
        roles[2] = FunctionRole(turnstile, _sels(Turnstile.facilitate.selector), Roles.SOLVER);
        roles[3] = FunctionRole(turnstile, _sels(Turnstile.handleReceivedMessage.selector), Roles.MESSAGING_ADAPTER);
        bytes4[] memory adapterSels = new bytes4[](3);
        adapterSels[0] = MessagingAdapter.setAllowMessagesFromChain.selector;
        adapterSels[1] = MessagingAdapter.setAllowMessagesToChain.selector;
        adapterSels[2] = MessagingAdapter.setPeerGasLimit.selector;
        roles[4] = FunctionRole(address(chainDeployment.messagingAdapter), adapterSels, Roles.FAST_ADMIN);
    }

    /// @notice Restricted functions mapped to a role other than ADMIN on the hub, on top of chainFunctionRoles.
    function hubFunctionRoles(HubDeployment memory hubDeployment) internal pure returns (FunctionRole[] memory roles) {
        roles = new FunctionRole[](8);

        bytes4[] memory freezeSels = new bytes4[](4);
        freezeSels[0] = AddressFreezeList.freeze.selector;
        freezeSels[1] = AddressFreezeList.freezeAccounts.selector;
        freezeSels[2] = AddressFreezeList.unfreeze.selector;
        freezeSels[3] = AddressFreezeList.unfreezeAccounts.selector;
        roles[0] = FunctionRole(address(hubDeployment.addressFreezeList), freezeSels, Roles.FREEZE_MANAGER);

        roles[1] = FunctionRole(address(hubDeployment.depot), _sels(Depot.pause.selector), Roles.PAUSER);
        roles[2] = FunctionRole(address(hubDeployment.depot), _sels(Depot.unpause.selector), Roles.FAST_ADMIN);

        bytes4[] memory depotSels = new bytes4[](6);
        depotSels[0] = Depot.transferFrom.selector;
        depotSels[1] = Depot.transferAmong.selector;
        depotSels[2] = Depot.mint.selector;
        depotSels[3] = Depot.burn.selector;
        depotSels[4] = Depot.reserve.selector;
        depotSels[5] = Depot.release.selector;
        roles[3] = FunctionRole(address(hubDeployment.depot), depotSels, Roles.CONDUCTOR);
        roles[4] = FunctionRole(address(hubDeployment.depot), _sels(Depot.advanceEpoch.selector), Roles.CONDUCTOR);

        bytes4[] memory warehouseSels = new bytes4[](2);
        warehouseSels[0] = HubWarehouseConductor.receiveDeposit.selector;
        warehouseSels[1] = HubWarehouseConductor.executeWithdrawal.selector;
        roles[5] = FunctionRole(address(hubDeployment.hubWarehouseConductor), warehouseSels, Roles.TURNSTILE);

        roles[6] = FunctionRole(
            address(hubDeployment.spotSwapConductor), _sels(SpotSwapConductor.settle.selector), Roles.SOLVER
        );
        roles[7] = FunctionRole(
            address(hubDeployment.delayedSettlementSwapConductor),
            _sels(DelayedSettlementSwapConductor.settle.selector),
            Roles.SOLVER
        );
    }

    /// @notice Roles granted on every chain, hub included.
    function chainRoleGrants(
        ChainConfig memory chainConfig,
        ChainDeployment memory chainDeployment
    )
        internal
        pure
        returns (RoleGrant[] memory grants)
    {
        grants = new RoleGrant[](4);
        grants[0] = RoleGrant(Roles.PAUSER, chainConfig.pauser, 0);
        grants[1] = RoleGrant(Roles.FAST_ADMIN, chainConfig.adminMultisig, 0);
        grants[2] = RoleGrant(Roles.SOLVER, chainConfig.solver, 0);
        grants[3] = RoleGrant(Roles.MESSAGING_ADAPTER, address(chainDeployment.messagingAdapter), 0);
    }

    /// @notice Roles granted on the hub, on top of chainRoleGrants.
    function hubRoleGrants(
        HubConfig memory hubConfig,
        ChainDeployment memory chainDeployment,
        HubDeployment memory hubDeployment
    )
        internal
        pure
        returns (RoleGrant[] memory grants)
    {
        grants = new RoleGrant[](6);
        grants[0] = RoleGrant(Roles.FREEZE_MANAGER, hubConfig.freezeManager, 0);
        grants[1] = RoleGrant(Roles.TURNSTILE, address(chainDeployment.turnstile), 0);
        grants[2] = RoleGrant(Roles.CONDUCTOR, address(hubDeployment.hubWarehouseConductor), 0);
        grants[3] = RoleGrant(Roles.CONDUCTOR, address(hubDeployment.userConductor), 0);
        grants[4] = RoleGrant(Roles.CONDUCTOR, address(hubDeployment.spotSwapConductor), 0);
        grants[5] = RoleGrant(Roles.CONDUCTOR, address(hubDeployment.delayedSettlementSwapConductor), 0);
    }

    /// @notice Conductor functions reachable through generic messages on the hub.
    function routables(HubDeployment memory hubDeployment) internal pure returns (TargetSelectors[] memory targets) {
        targets = new TargetSelectors[](4);
        bytes4[] memory warehouseSels = new bytes4[](2);
        warehouseSels[0] = HubWarehouseConductor.requestWithdrawal.selector;
        warehouseSels[1] = HubWarehouseConductor.cancelWithdrawal.selector;
        targets[0] = TargetSelectors(address(hubDeployment.hubWarehouseConductor), warehouseSels);

        bytes4[] memory userSels = new bytes4[](3);
        userSels[0] = UserConductor.requestTransfer.selector;
        userSels[1] = UserConductor.executeTransfer.selector;
        userSels[2] = UserConductor.cancelTransfer.selector;
        targets[1] = TargetSelectors(address(hubDeployment.userConductor), userSels);

        bytes4[] memory spotSels = new bytes4[](2);
        spotSels[0] = SpotSwapConductor.preApprove.selector;
        spotSels[1] = SwapConductor.requestOrderCancellation.selector;
        targets[2] = TargetSelectors(address(hubDeployment.spotSwapConductor), spotSels);

        bytes4[] memory delayedSels = new bytes4[](5);
        delayedSels[0] = DelayedSettlementSwapConductor.preApprove.selector;
        delayedSels[1] = SwapConductor.requestOrderCancellation.selector;
        delayedSels[2] = DelayedSettlementSwapConductor.requestRepay.selector;
        delayedSels[3] = DelayedSettlementSwapConductor.executeRepay.selector;
        delayedSels[4] = DelayedSettlementSwapConductor.resolveExpired.selector;
        targets[3] = TargetSelectors(address(hubDeployment.delayedSettlementSwapConductor), delayedSels);
    }

    function _sels(bytes4 selector) private pure returns (bytes4[] memory sels) {
        sels = new bytes4[](1);
        sels[0] = selector;
    }

    // ========================================= CONFIG =========================================

    function readChainConfig(string memory dir, uint256 chainId)
        internal
        view
        returns (ChainConfig memory chainConfig)
    {
        string memory toml = vm.readFile(string.concat(dir, "/config/", vm.toString(chainId), ".toml"));
        chainConfig.adminMultisig = toml.readAddress(".admin_multisig");
        chainConfig.adminDelay = uint32(toml.readUint(".admin_delay"));
        chainConfig.vault = toml.readAddress(".vault");
        chainConfig.ccipRouter = toml.readAddress(".ccip_router");
        chainConfig.ccipSelector = uint64(vm.parseUint(toml.readString(".ccip_selector")));
        chainConfig.messageGasLimit = uint64(toml.readUint(".message_gas_limit"));
        chainConfig.minimumMessageGas = uint64(toml.readUint(".minimum_message_gas"));
        chainConfig.finality = readFinality(toml);
        chainConfig.pauser = toml.readAddress(".pauser");
        chainConfig.solver = toml.readAddress(".solver");
        chainConfig.assets = toml.readAddressArray(".assets");
    }

    /// @notice Encodes .finality ("full", "safe" or "blocks") and, for "blocks", .finality_blocks (1 to 65535).
    function readFinality(string memory toml) internal pure returns (bytes4) {
        bytes32 mode = keccak256(bytes(toml.readString(".finality")));
        if (mode == keccak256("full")) return FinalityCodec.WAIT_FOR_FINALITY_FLAG;
        if (mode == keccak256("safe")) return FinalityCodec.WAIT_FOR_SAFE_FLAG;
        require(mode == keccak256("blocks"), "config: unknown finality");
        uint256 blocks = toml.readUint(".finality_blocks");
        require(blocks != 0 && blocks <= FinalityCodec.MAX_BLOCK_DEPTH, "config: finality_blocks out of range");
        return bytes4(uint32(blocks));
    }

    function readHubConfig(string memory dir) internal view returns (HubConfig memory hubConfig) {
        string memory toml = vm.readFile(string.concat(dir, "/config/hub.toml"));
        hubConfig.chainId = uint64(toml.readUint(".chain_id"));
        hubConfig.freezeManager = toml.readAddress(".freeze_manager");
        hubConfig.surplusRecipient = toml.readAddress(".surplus_recipient");
        hubConfig.penaltyRecipient = toml.readAddress(".penalty_recipient");
    }

    /// @notice Reverts on a zero value, which the configs use as a placeholder. minimum_message_gas may be zero.
    function validateChainConfig(ChainConfig memory chainConfig) internal pure {
        require(chainConfig.adminMultisig != address(0), "config: admin_multisig is zero");
        require(chainConfig.adminDelay != 0, "config: admin_delay is zero");
        require(chainConfig.vault != address(0), "config: vault is zero");
        require(chainConfig.ccipRouter != address(0), "config: ccip_router is zero");
        require(chainConfig.ccipSelector != 0, "config: ccip_selector is zero");
        require(chainConfig.messageGasLimit != 0, "config: message_gas_limit is zero");
        require(chainConfig.pauser != address(0), "config: pauser is zero");
        require(chainConfig.solver != address(0), "config: solver is zero");
        require(chainConfig.assets.length != 0, "config: assets is empty");
        for (uint256 i; i < chainConfig.assets.length; i++) {
            require(chainConfig.assets[i] != address(0), "config: assets has a zero address");
        }
    }

    /// @notice Reverts on a zero chain ID. The hub-only addresses are checked by deployHub, their only user.
    function validateHubConfig(HubConfig memory hubConfig) internal pure {
        require(hubConfig.chainId != 0, "config: chain_id is zero");
    }

    /// @notice Chain IDs of every chain configured under dir/config other than the hub, in directory order.
    function spokeChainIds(string memory dir, uint256 hubChainId) internal view returns (uint64[] memory ids) {
        VmSafe.DirEntry[] memory entries = vm.readDir(string.concat(dir, "/config"));
        ids = new uint64[](entries.length);
        uint256 n;
        for (uint256 i; i < entries.length; i++) {
            string[] memory parts = vm.split(entries[i].path, "/");
            string memory name = parts[parts.length - 1];
            if (!vm.contains(name, ".toml") || vm.contains(name, "hub.toml")) continue;
            uint256 chainId = vm.parseUint(vm.replace(name, ".toml", ""));
            if (chainId != hubChainId) ids[n++] = uint64(chainId);
        }
        assembly ("memory-safe") {
            mstore(ids, n)
        }
    }

    // ========================================= ARTIFACTS =========================================

    /// @notice Path of a chain's artifact, hub included.
    function artifactPath(string memory dir, uint256 chainId) internal pure returns (string memory) {
        return string.concat(dir, "/", vm.toString(chainId), ".json");
    }

    function hubArtifactPath(string memory dir) internal pure returns (string memory) {
        return string.concat(dir, "/hub.json");
    }

    /// @notice Whether chainId is the deployed hub: its artifact exists and the hub artifact records it.
    function isHubChain(string memory dir, uint256 chainId) internal view returns (bool) {
        return vm.exists(hubArtifactPath(dir)) && vm.exists(artifactPath(dir, chainId))
            && readHubDeployment(dir).chainId == chainId;
    }

    function writeChainArtifact(string memory dir, ChainDeployment memory chainDeployment) internal {
        string memory key = "chain";
        vm.serializeUint(key, "chainId", chainDeployment.chainId);
        vm.serializeUint(key, "hubChainId", chainDeployment.hubChainId);
        vm.serializeAddress(key, "deployer", chainDeployment.deployer);
        vm.serializeAddress(key, "adminMultisig", chainDeployment.adminMultisig);
        vm.serializeUint(key, "adminDelay", chainDeployment.adminDelay);
        vm.serializeAddress(key, "accessManager", address(chainDeployment.accessManager));
        vm.serializeAddress(key, "turnstile", address(chainDeployment.turnstile));
        string memory json = vm.serializeAddress(key, "messagingAdapter", address(chainDeployment.messagingAdapter));
        vm.writeJson(json, artifactPath(dir, chainDeployment.chainId));
    }

    function writeHubArtifact(string memory dir, HubDeployment memory hubDeployment) internal {
        string memory key = "hub";
        vm.serializeUint(key, "chainId", hubDeployment.chainId);
        vm.serializeAddress(key, "addressFreezeList", address(hubDeployment.addressFreezeList));
        vm.serializeAddress(key, "depot", address(hubDeployment.depot));
        vm.serializeAddress(key, "hubWarehouseConductor", address(hubDeployment.hubWarehouseConductor));
        vm.serializeAddress(key, "userConductor", address(hubDeployment.userConductor));
        vm.serializeAddress(key, "spotSwapConductor", address(hubDeployment.spotSwapConductor));
        string memory json = vm.serializeAddress(
            key, "delayedSettlementSwapConductor", address(hubDeployment.delayedSettlementSwapConductor)
        );
        vm.writeJson(json, hubArtifactPath(dir));
    }

    function readChainDeployment(
        string memory dir,
        uint256 chainId
    )
        internal
        view
        returns (ChainDeployment memory chainDeployment)
    {
        string memory json = vm.readFile(artifactPath(dir, chainId));
        chainDeployment.chainId = uint64(stdJson.readUint(json, ".chainId"));
        chainDeployment.hubChainId = uint64(stdJson.readUint(json, ".hubChainId"));
        chainDeployment.deployer = stdJson.readAddress(json, ".deployer");
        chainDeployment.adminMultisig = stdJson.readAddress(json, ".adminMultisig");
        chainDeployment.adminDelay = uint32(stdJson.readUint(json, ".adminDelay"));
        chainDeployment.accessManager = AccessManager(stdJson.readAddress(json, ".accessManager"));
        chainDeployment.turnstile = Turnstile(stdJson.readAddress(json, ".turnstile"));
        chainDeployment.messagingAdapter = CCIPMessagingAdapter(payable(stdJson.readAddress(json, ".messagingAdapter")));
    }

    function readHubDeployment(string memory dir) internal view returns (HubDeployment memory hubDeployment) {
        string memory json = vm.readFile(hubArtifactPath(dir));
        hubDeployment.chainId = uint64(stdJson.readUint(json, ".chainId"));
        hubDeployment.addressFreezeList = AddressFreezeList(stdJson.readAddress(json, ".addressFreezeList"));
        hubDeployment.depot = Depot(stdJson.readAddress(json, ".depot"));
        hubDeployment.hubWarehouseConductor = HubWarehouseConductor(stdJson.readAddress(json, ".hubWarehouseConductor"));
        hubDeployment.userConductor = UserConductor(stdJson.readAddress(json, ".userConductor"));
        hubDeployment.spotSwapConductor = SpotSwapConductor(stdJson.readAddress(json, ".spotSwapConductor"));
        hubDeployment.delayedSettlementSwapConductor =
            DelayedSettlementSwapConductor(stdJson.readAddress(json, ".delayedSettlementSwapConductor"));
    }

    /// @notice Reverts if this chain already has an artifact, except while Forge resumes a partial broadcast.
    function requireNoArtifact(string memory dir) internal view {
        if (vm.isContext(VmSafe.ForgeContext.ScriptResume)) return;
        require(!vm.exists(artifactPath(dir, block.chainid)), "deployment: artifact exists for this chain");
    }

    /// @notice Reverts if the hub artifact exists, except while Forge resumes a partial broadcast.
    function requireNoHubArtifact(string memory dir) internal view {
        if (vm.isContext(VmSafe.ForgeContext.ScriptResume)) return;
        require(!vm.exists(hubArtifactPath(dir)), "deployment: hub artifact exists");
    }

    /// @notice Whether artifacts are written: only on broadcast, so dry runs leave no files.
    function shouldWriteArtifact() internal view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
    }

}
