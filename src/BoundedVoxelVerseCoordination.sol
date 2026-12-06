// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./BoundedAgentExecutor.sol";
import "./IAgentCoordination.sol";
import "./BoundedCoordination.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title BoundedVoxelVerseCoordination
 * @notice Integrates ERC-8001 consensus with BoundedAgentExecutor guardrails
 * @author Kwame Bryan (@KBryan)
 *
 * Architecture:
 *   1. CONSENSUS: ERC-8001 (propose → accept → READY)
 *   2. BOUNDED EXECUTION: Verify consensus + enforce policy/budget
 *
 * Key insight: Consensus ≠ Unlimited Execution
 */
contract BoundedVoxelVerseCoordination is Ownable {
    using SafeERC20 for IERC20;

    // =============================================================
    // ERRORS
    // =============================================================

    error ConsensusNotReached();
    error CoordinationExpired();
    error InvalidCoordinationType();
    error NotParticipant();
    error AlreadyExecuted();
    error TargetMismatch();
    error AmountMismatch();
    error AssetMismatch();
    error ContextMismatch();
    error PayloadMismatch();
    error AgentNotBuyer();

    // =============================================================
    // EVENTS  
    // =============================================================

    event BoundedCoordinationExecuted(
        bytes32 indexed intentHash,
        address indexed agent,
        address target,
        uint256 amount
    );

    event NPCRegistered(address indexed npc, string name);
    event ItemPurchased(address indexed buyer, address indexed seller, bytes32 itemId, uint256 price);

    // =============================================================
    // CONSTANTS
    // =============================================================

    bytes32 public constant PURCHASE_TYPE = keccak256("PURCHASE_COORD_V1");

    // =============================================================
    // STATE
    // =============================================================

    IAgentCoordination public immutable coordination;
    BoundedAgentExecutor public immutable executor;
    IERC20 public immutable paymentToken;

    mapping(address => bool) public registeredNPCs;
    mapping(address => string) public npcNames;
    mapping(address => mapping(bytes32 => uint256)) public inventory;
    mapping(bytes32 => bool) public executedCoordinations;

    // =============================================================
    // STRUCTS (for reducing stack depth)
    // =============================================================

    struct BoundedExecutionParams {
        bytes32 intentHash;
        BoundedAgentExecutor.BoundedIntent boundedIntent;
        BoundedAgentExecutor.BoundedPayload boundedPayload;
        bytes agentSignature;
        bytes32[] policyProof;
        bytes coordinationData;
    }

    // =============================================================
    // CONSTRUCTOR
    // =============================================================

    /// @dev Deploys its own BoundedCoordination, which only this contract can execute. Agents propose
    ///      and accept purchases there (see `coordination`).
    constructor(
        address _executor,
        address _paymentToken
    ) Ownable(msg.sender) {
        coordination = IAgentCoordination(address(new BoundedCoordination(address(this))));
        executor = BoundedAgentExecutor(payable(_executor));
        paymentToken = IERC20(_paymentToken);
    }

    // =============================================================
    // ADMIN
    // =============================================================

    function registerNPC(address npc, string calldata name) external onlyOwner {
        registeredNPCs[npc] = true;
        npcNames[npc] = name;
        emit NPCRegistered(npc, name);
    }

    // =============================================================
    // BOUNDED COORDINATION EXECUTION
    // =============================================================

    /**
     * @notice Execute a coordination that reached consensus, with bounded guardrails
     * @param intentHash The ERC-8001 intent hash
     * @param boundedIntent The bounded execution intent (signed by agent)
     * @param boundedPayload Execution parameters
     * @param agentSignature Agent's signature on boundedIntent
     * @param rule Policy-leaf fields (maxAmount, calldataHash) for the leaf being proven
     * @param policyProof Merkle proof that operation is allowed
     * @param payload The ERC-8001 payload every participant accepted; its hash must match the proposal
     */
    function executeBoundedCoordination(
        bytes32 intentHash,
        BoundedAgentExecutor.BoundedIntent calldata boundedIntent,
        BoundedAgentExecutor.BoundedPayload calldata boundedPayload,
        bytes calldata agentSignature,
        BoundedAgentExecutor.PolicyRule calldata rule,
        bytes32[] calldata policyProof,
        IAgentCoordination.CoordinationPayload calldata payload
    ) external {
        // 1. Check not already executed
        if (executedCoordinations[intentHash]) revert AlreadyExecuted();

        // 2. Verify consensus and get participants
        _verifyConsensus(intentHash);

        // 2b. The purchase is the one every participant accepted, and the agent signed for this coordination
        _verifyAgreedPurchase(intentHash, boundedIntent.agentId, boundedPayload.context, payload);

        // 3. Mark as executed, here and in the ERC-8001 contract. executeCoordination re-checks
        //    expiry, the payload and every acceptance, and moves no funds; it makes this the only
        //    execution of the coordination.
        executedCoordinations[intentHash] = true;
        coordination.executeCoordination(intentHash, payload, "");

        // 4. Execute bounded purchase
        _executeBoundedPurchase(
            boundedIntent,
            boundedPayload,
            agentSignature,
            rule,
            policyProof,
            payload.coordinationData
        );

        emit BoundedCoordinationExecuted(
            intentHash,
            boundedIntent.agentId,
            boundedPayload.target,
            boundedPayload.amount
        );
    }

    /**
     * @notice Verify ERC-8001 consensus was reached
     */
    function _verifyConsensus(bytes32 intentHash) internal view {
        (
            IAgentCoordination.Status status,
            ,
            address[] memory participants,
            ,
            uint256 expiry
        ) = coordination.getCoordinationStatus(intentHash);

        if (status != IAgentCoordination.Status.Ready) {
            revert ConsensusNotReached();
        }
        if (block.timestamp >= expiry) revert CoordinationExpired();

        // Verify caller is a participant
        bool isParticipant = false;
        for (uint i = 0; i < participants.length; i++) {
            if (participants[i] == msg.sender) {
                isParticipant = true;
                break;
            }
        }
        if (!isParticipant) revert NotParticipant();
    }

    /**
     * @notice Bind the bounded execution to the ERC-8001 coordination it claims to execute
     * @dev Without this, a participant could pair a ready coordination with purchase data no one
     *      agreed to, or with the agent's bounded intent for a different coordination.
     */
    function _verifyAgreedPurchase(
        bytes32 intentHash,
        address agent,
        bytes32 context,
        IAgentCoordination.CoordinationPayload calldata payload
    ) internal view {
        IAgentCoordinationPayload c = IAgentCoordinationPayload(address(coordination));
        if (c.hashPayload(payload) != c.getPayloadHash(intentHash)) revert PayloadMismatch();
        if (payload.coordinationType != PURCHASE_TYPE) revert InvalidCoordinationType();
        if (context != coordinationContext(intentHash)) revert ContextMismatch();
        (address buyer,,,) = abi.decode(payload.coordinationData, (address, address, bytes32, uint256));
        if (buyer != agent) revert AgentNotBuyer(); // the buyer pays, from their own budget
    }

    /**
     * @notice Execute a bounded purchase through the executor
     */
    function _executeBoundedPurchase(
        BoundedAgentExecutor.BoundedIntent calldata boundedIntent,
        BoundedAgentExecutor.BoundedPayload calldata boundedPayload,
        bytes calldata agentSignature,
        BoundedAgentExecutor.PolicyRule calldata rule,
        bytes32[] calldata policyProof,
        bytes calldata coordinationData
    ) internal {
        // Decode purchase data
        (
            address buyer,
            address seller,
            bytes32 itemId,
            uint256 price
        ) = abi.decode(coordinationData, (address, address, bytes32, uint256));

        // Verify bounded payload matches the agreed purchase
        if (boundedPayload.target != seller) revert TargetMismatch();
        if (boundedPayload.amount != price) revert AmountMismatch();
        if (boundedPayload.asset != address(paymentToken)) revert AssetMismatch();

        // Execute through bounded executor (enforces policy + budget)
        executor.execute(
            boundedIntent,
            boundedPayload,
            "", // No calldata for simple transfer
            agentSignature,
            rule,
            policyProof
        );

        // Credit item to buyer
        inventory[buyer][itemId] += 1;

        emit ItemPurchased(buyer, seller, itemId, price);
    }

    // =============================================================
    // SIMPLE BOUNDED PURCHASE (No ERC-8001)
    // =============================================================

    /**
     * @notice Direct bounded purchase without ERC-8001 coordination
     */
    function boundedPurchase(
        BoundedAgentExecutor.BoundedIntent calldata boundedIntent,
        BoundedAgentExecutor.BoundedPayload calldata boundedPayload,
        bytes calldata agentSignature,
        BoundedAgentExecutor.PolicyRule calldata rule,
        bytes32[] calldata policyProof,
        bytes32 itemId
    ) external {
        require(registeredNPCs[boundedPayload.target], "Not registered NPC");
        if (boundedPayload.context != purchaseContext(itemId)) revert ContextMismatch();

        executor.execute(
            boundedIntent,
            boundedPayload,
            "",
            agentSignature,
            rule,
            policyProof
        );

        inventory[boundedIntent.agentId][itemId] += 1;

        emit ItemPurchased(
            boundedIntent.agentId,
            boundedPayload.target,
            itemId,
            boundedPayload.amount
        );
    }

    /// @notice The `payload.context` an agent signs for executeBoundedCoordination.
    /// @dev Binds the bounded intent to one ERC-8001 coordination, whose payload fixes buyer,
    ///      seller, item and price.
    function coordinationContext(bytes32 intentHash) public pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("BoundedVoxelVerseCoordination.executeBoundedCoordination"), intentHash));
    }

    /// @notice The `payload.context` an agent signs to buy `itemId` through boundedPurchase.
    function purchaseContext(bytes32 itemId) public pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("BoundedVoxelVerseCoordination.boundedPurchase"), itemId));
    }

    // =============================================================
    // VIEW FUNCTIONS
    // =============================================================

    function getInventory(address player, bytes32 itemId) external view returns (uint256) {
        return inventory[player][itemId];
    }

    function wasExecuted(bytes32 intentHash) external view returns (bool) {
        return executedCoordinations[intentHash];
    }

    function getPolicyState() external view returns (bytes32 policyRoot, uint256 policyEpoch) {
        policyRoot = executor.policyRoot();
        policyEpoch = executor.policyEpoch();
    }

    function getAgentBudgetState(address agent) external view returns (
        uint64 nonce,
        uint256 budget,
        uint256 spentInWindow
    ) {
        return executor.getAgentState(agent, address(paymentToken));
    }
}
