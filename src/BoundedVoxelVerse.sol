// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./BoundedAgentExecutor.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title BoundedVoxelVerse
 * @notice Game economy with bounded agent execution (standalone, no ERC-8001 inheritance)
 * @dev Use with VoxelVerseCoordination for full ERC-8001 + bounded execution
 * @author Kwame Bryan (@KBryan)
 *
 * This contract handles:
 * - NPC registration and inventory
 * - Bounded purchases through BoundedAgentExecutor
 * - Direct game interactions
 *
 * For multi-party coordination, use VoxelVerseCoordination separately.
 */
contract BoundedVoxelVerse is Ownable {
    using SafeERC20 for IERC20;

    // =============================================================
    // ERRORS
    // =============================================================

    error NotRegisteredNPC();
    error InsufficientInventory();
    error BoundedExecutionFailed();
    error ContextMismatch();

    // =============================================================
    // EVENTS
    // =============================================================

    event NPCRegistered(address indexed npc, string name);
    event ItemPurchased(address indexed buyer, address indexed seller, bytes32 itemId, uint256 price);
    event QuestCompleted(address indexed player, bytes32 questId, uint256 reward);

    // =============================================================
    // STATE
    // =============================================================

    IERC20 public immutable paymentToken;
    BoundedAgentExecutor public immutable executor;

    mapping(address => bool) public registeredNPCs;
    mapping(address => string) public npcNames;
    mapping(address => mapping(bytes32 => uint256)) public inventory;
    mapping(address => mapping(bytes32 => bool)) public completedQuests;

    // =============================================================
    // CONSTRUCTOR
    // =============================================================

    constructor(address _paymentToken, address _executor) Ownable(msg.sender) {
        paymentToken = IERC20(_paymentToken);
        executor = BoundedAgentExecutor(payable(_executor));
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
    // DIRECT PURCHASE (without ERC-8001 coordination)
    // =============================================================

    /**
     * @notice Direct purchase from NPC (buyer pays, gets item)
     * @dev Requires buyer to have approved this contract for USDC
     */
    function purchaseFromNPC(
        address seller,
        bytes32 itemId,
        uint256 price
    ) external {
        if (!registeredNPCs[seller]) revert NotRegisteredNPC();

        // Transfer payment
        paymentToken.safeTransferFrom(msg.sender, seller, price);
        
        // Credit item
        inventory[msg.sender][itemId] += 1;

        emit ItemPurchased(msg.sender, seller, itemId, price);
    }

    // =============================================================
    // BOUNDED AGENT PURCHASE
    // =============================================================

    /**
     * @notice Execute purchase through BoundedAgentExecutor
     * @dev Agent signs intent, solver submits with policy proof
     */
    function boundedPurchase(
        BoundedAgentExecutor.BoundedIntent calldata intent,
        BoundedAgentExecutor.BoundedPayload calldata payload,
        bytes calldata callData,
        bytes calldata signature,
        BoundedAgentExecutor.PolicyRule calldata rule,
        bytes32[] calldata policyProof,
        bytes32 itemId
    ) external {
        // Verify seller is registered NPC
        if (!registeredNPCs[payload.target]) revert NotRegisteredNPC();
        // The agent signed which item this payment is for
        if (payload.context != purchaseContext(itemId)) revert ContextMismatch();

        // Execute through bounded executor (enforces policy + budget)
        executor.execute(intent, payload, callData, signature, rule, policyProof);

        // Credit item to buyer (agent)
        inventory[intent.agentId][itemId] += 1;

        emit ItemPurchased(intent.agentId, payload.target, itemId, payload.amount);
    }

    /// @notice The `payload.context` an agent signs to buy `itemId` through boundedPurchase.
    function purchaseContext(bytes32 itemId) public pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("BoundedVoxelVerse.boundedPurchase"), itemId));
    }

    // =============================================================
    // QUEST COMPLETION
    // =============================================================

    /**
     * @notice Complete quest and receive reward
     * @dev Only owner can mark quests complete (game server authority)
     */
    function completeQuest(
        address player,
        bytes32 questId,
        uint256 reward,
        bytes32 rewardItemId
    ) external onlyOwner {
        require(!completedQuests[player][questId], "Already completed");

        completedQuests[player][questId] = true;

        if (reward > 0) {
            paymentToken.safeTransfer(player, reward);
        }

        if (rewardItemId != bytes32(0)) {
            inventory[player][rewardItemId] += 1;
        }

        emit QuestCompleted(player, questId, reward);
    }

    // =============================================================
    // VIEW FUNCTIONS
    // =============================================================

    function getInventory(address player, bytes32 itemId) external view returns (uint256) {
        return inventory[player][itemId];
    }

    function isQuestDone(address player, bytes32 questId) external view returns (bool) {
        return completedQuests[player][questId];
    }
}
