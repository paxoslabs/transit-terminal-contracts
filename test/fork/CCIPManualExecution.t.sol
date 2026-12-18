// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.37;

import { Test } from "forge-std/Test.sol";
import { AccessManager } from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import { Client } from "@chainlink/contracts-ccip/libraries/Client.sol";
import { Internal } from "@chainlink/contracts-ccip/libraries/Internal.sol";
import { MessageV1Codec } from "@chainlink/contracts-ccip/libraries/MessageV1Codec.sol";
import { FinalityCodec } from "@chainlink/contracts-ccip/libraries/FinalityCodec.sol";
import { ICrossChainVerifierResolver } from "@chainlink/contracts-ccip/interfaces/ICrossChainVerifierResolver.sol";
import { CCIPMessagingAdapter } from "src/messaging/CCIPMessagingAdapter.sol";
import { MockMessagingReceiver } from "test/mocks/MessagingAdapterMocks.sol";

/// @dev The parts of the live OffRamp 2.0.0 (contracts-ccip offRamp/OffRamp.sol) this test uses.
interface IOffRamp {

    struct SourceChainConfig {
        address router;
        bool isEnabled;
        bytes[] onRamps;
        address[] defaultCCVs;
        address[] laneMandatedCCVs;
    }

    function getSourceChainConfig(uint64 sourceChainSelector) external view returns (SourceChainConfig memory);

    function getCCVsForMessage(bytes calldata encodedMessage)
        external
        view
        returns (address[] memory requiredCCVs, address[] memory optionalCCVs, uint8 threshold);

    function execute(
        bytes calldata encodedMessage,
        address[] calldata ccvs,
        bytes[] calldata verifierResults,
        uint32 gasLimitOverride
    )
        external;

    function getExecutionState(bytes32 messageId) external view returns (Internal.MessageExecutionState);

}

/// @dev Stands in for the committee verifier, whose signatures a test cannot produce.
contract AcceptingVerifier {

    function verifyMessage(MessageV1Codec.MessageV1 calldata, bytes32, bytes calldata) external pure { }

}

/// @notice Executes a spoke-to-hub message sent with Client.NO_EXECUTION_ADDRESS through the live Ethereum OffRamp, as
/// a manual executor would: an arbitrary caller with a gas limit override.
contract CCIPManualExecutionTest is Test {

    address constant ETH_OFF_RAMP = 0x408428bca0e24A25ac8baAc1b70f64AF257717c3;
    uint64 constant ETH_SELECTOR = 5_009_297_550_715_157_269;
    uint64 constant ARBITRUM_SELECTOR = 4_949_039_107_694_359_620;
    uint64 constant ARBITRUM_CHAIN_ID = 42_161;
    uint32 constant GAS_LIMIT_OVERRIDE = 200_000;

    address spokeAdapter = makeAddr("spokeAdapter");
    bytes payload = abi.encode(uint8(0), bytes("deposit"));

    MockMessagingReceiver turnstile;
    CCIPMessagingAdapter hubAdapter;

    function testForkLiveOffRampExecutesMessageWithoutExecutorFromAnyCaller() public {
        string memory rpc = vm.envOr("ETH_RPC", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);

        IOffRamp.SourceChainConfig memory lane = IOffRamp(ETH_OFF_RAMP).getSourceChainConfig(ARBITRUM_SELECTOR);
        assertTrue(lane.isEnabled, "arbitrum lane not enabled on the live offramp");

        turnstile = new MockMessagingReceiver();
        hubAdapter =
            new CCIPMessagingAdapter(address(new AccessManager(address(this))), address(turnstile), 1, lane.router);
        hubAdapter.setPeer(
            ARBITRUM_CHAIN_ID, bytes32(uint256(uint160(spokeAdapter))), ARBITRUM_SELECTOR, 1_000_000, 0, true, true
        );

        // The message a spoke adapter sends with noExecutionAddress: no executor and no receive gas.
        MessageV1Codec.MessageV1 memory message = MessageV1Codec.MessageV1({
            sourceChainSelector: ARBITRUM_SELECTOR,
            destChainSelector: ETH_SELECTOR,
            messageNumber: 1,
            executionGasLimit: 0,
            ccipReceiveGasLimit: 0,
            finality: FinalityCodec.WAIT_FOR_FINALITY_FLAG,
            ccvAndExecutorHash: bytes32(0),
            onRampAddress: lane.onRamps[0],
            offRampAddress: abi.encodePacked(ETH_OFF_RAMP),
            sender: abi.encode(spokeAdapter),
            receiver: abi.encodePacked(address(hubAdapter)),
            destBlob: "",
            tokenTransfer: new MessageV1Codec.TokenTransferV1[](0),
            data: payload
        });
        (address[] memory ccvs,,) = IOffRamp(ETH_OFF_RAMP).getCCVsForMessage(MessageV1Codec._encodeMessageV1(message));
        message.ccvAndExecutorHash = MessageV1Codec._computeCCVAndExecutorHash(ccvs, Client.NO_EXECUTION_ADDRESS);
        bytes memory encodedMessage = MessageV1Codec._encodeMessageV1(message);

        AcceptingVerifier verifier = new AcceptingVerifier();
        bytes[] memory verifierResults = new bytes[](ccvs.length);
        for (uint256 i; i < ccvs.length; i++) {
            vm.mockCall(
                ccvs[i],
                abi.encodeWithSelector(ICrossChainVerifierResolver.getInboundImplementation.selector),
                abi.encode(address(verifier))
            );
        }

        vm.prank(makeAddr("anyone"));
        IOffRamp(ETH_OFF_RAMP).execute(encodedMessage, ccvs, verifierResults, GAS_LIMIT_OVERRIDE);

        assertEq(
            uint8(IOffRamp(ETH_OFF_RAMP).getExecutionState(keccak256(encodedMessage))),
            uint8(Internal.MessageExecutionState.SUCCESS),
            "message not executed"
        );
        assertEq(turnstile.callCount(), 1, "turnstile not called once");
        assertEq(turnstile.lastChainId(), ARBITRUM_CHAIN_ID, "source chain not mapped from selector");
        assertEq(turnstile.lastPayload(), payload, "payload not delivered");
    }

}
