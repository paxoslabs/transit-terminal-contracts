// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import { CCIPReceiver } from "@chainlink/contracts-ccip/applications/CCIPReceiver.sol";
import { IRouterClient } from "@chainlink/contracts-ccip/interfaces/IRouterClient.sol";
import { Client } from "@chainlink/contracts-ccip/libraries/Client.sol";
import { ExtraArgsCodec } from "@chainlink/contracts-ccip/libraries/ExtraArgsCodec.sol";
import { FinalityCodec } from "@chainlink/contracts-ccip/libraries/FinalityCodec.sol";
import { SafeCastLib } from "solady/utils/SafeCastLib.sol";
import { MessagingAdapter } from "src/messaging/MessagingAdapter.sol";

/**
 * @title CCIPMessagingAdapter
 * @notice MessagingAdapter over Chainlink CCIP. Peers are mapped to CCIP chain selectors through remoteId, and the
 * bridge fee is paid in native gas.
 * @custom:security-contact security@paxoslabs.com
 */
contract CCIPMessagingAdapter is MessagingAdapter, CCIPReceiver {

    /// @notice FinalityCodec-encoded finality accepted on messages from every chain: all flags (high 16 bits) and any
    /// block depth from 1 (low 16 bits). CCIP accepts full finality regardless.
    bytes4 public constant ALLOWED_FINALITY = ~FinalityCodec.BLOCK_DEPTH_MASK | bytes4(uint32(1));

    /// @notice FinalityCodec-encoded finality requested on messages sent to each chain.
    mapping(uint64 chainId => bytes4) public requestedFinality;

    constructor(
        address _authority,
        address _localTurnstile,
        uint64 _hubChainId,
        address _router
    )
        MessagingAdapter(_authority, _localTurnstile, _hubChainId)
        CCIPReceiver(_router)
    { }

    /// @dev finality is one FinalityCodec mode: WAIT_FOR_FINALITY_FLAG (0x00000000), WAIT_FOR_SAFE_FLAG (0x00010000) or
    /// a block depth (0x00000001..0x0000FFFF). Sends revert unless the lane allows the mode.
    function setRequestedFinality(uint64 chainId, bytes4 finality) external restricted {
        requestedFinality[chainId] = finality;
    }

    /// @dev Returns ALLOWED_FINALITY, which accepts every finality mode. Each sender picks its finality with
    /// setRequestedFinality, so finality is configured on the sending side only.
    function getCCVsAndFinalityConfig(
        uint64,
        bytes calldata
    )
        external
        pure
        override
        returns (
            address[] memory requiredCCVs,
            address[] memory optionalCCVs,
            uint8 optionalThreshold,
            bytes4 allowedFinalityConfig
        )
    {
        return (new address[](0), new address[](0), 0, ALLOWED_FINALITY);
    }

    function _quote(
        uint64 chainId,
        uint64 gasLimit,
        bool noExecutionAddress,
        PeerConfig memory peer,
        bytes calldata payload
    )
        internal
        view
        override
        returns (uint256 bridgeFee)
    {
        return IRouterClient(getRouter())
            .getFee(
                SafeCastLib.toUint64(peer.remoteId), _buildMessage(chainId, peer, gasLimit, noExecutionAddress, payload)
            );
    }

    function _send(
        uint64 chainId,
        uint64 gasLimit,
        bool noExecutionAddress,
        PeerConfig memory peer,
        bytes calldata payload
    )
        internal
        override
        returns (bytes32 messageId)
    {
        // The router wraps and keeps all of msg.value (underpayment reverts), so overpayment is not refunded and no
        // ETH comes back to this adapter. Overpaid fees go to Chainlink's fee aggregator and are not recoverable.
        return IRouterClient(getRouter()).ccipSend{ value: msg.value }(
            SafeCastLib.toUint64(peer.remoteId), _buildMessage(chainId, peer, gasLimit, noExecutionAddress, payload)
        );
    }

    function _ccipReceive(Client.Any2EVMMessage memory message) internal override {
        _receive(chainIdForRemoteId[message.sourceChainSelector], bytes32(message.sender), message.data);
    }

    /// @dev extraArgs are GenericExtraArgsV3 (contracts-ccip v2.0.0 ExtraArgsCodec) requesting the chain's
    /// requestedFinality (default full finality, which every lane allows). V3 has no ordering flag; messages don't need
    /// ordering. V3's gasLimit is uint32, so a larger gasLimit reverts.
    function _buildMessage(
        uint64 chainId,
        PeerConfig memory peer,
        uint64 gasLimit,
        bool noExecutionAddress,
        bytes calldata payload
    )
        internal
        view
        returns (Client.EVM2AnyMessage memory)
    {
        ExtraArgsCodec.GenericExtraArgsV3 memory extraArgs;
        extraArgs.gasLimit = SafeCastLib.toUint32(gasLimit);
        extraArgs.requestedFinalityConfig = requestedFinality[chainId];
        if (noExecutionAddress) extraArgs.executor = Client.NO_EXECUTION_ADDRESS;
        return Client.EVM2AnyMessage({
            receiver: abi.encode(peer.peer),
            data: payload,
            tokenAmounts: new Client.EVMTokenAmount[](0),
            feeToken: address(0),
            extraArgs: ExtraArgsCodec._encodeGenericExtraArgsV3(extraArgs)
        });
    }

}
