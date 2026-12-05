// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./AgentCoordination.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title VoxelVerseCoordination
 * @notice ERC-8001 implementation for VoxelVerse game economy
 * @dev Extends AgentCoordination with game-specific execution logic
 * @author Kwame Bryan (@KBryan)
 *
 * Supports coordination types:
 * - PURCHASE_COORD_V1: NPC shop purchases
 * - QUEST_REWARD_COORD_V1: Quest completion rewards
 * - TRADE_COORD_V1: Player-to-player trades
 */
contract VoxelVerseCoordination is AgentCoordination, Ownable {
    using SafeERC20 for IERC20;

    // =========================================================================
    // CONSTANTS
    // =========================================================================

    bytes32 public constant PURCHASE_COORD = keccak256("PURCHASE_COORD_V1");
    bytes32 public constant QUEST_REWARD_COORD = keccak256("QUEST_REWARD_COORD_V1");
    bytes32 public constant TRADE_COORD = keccak256("TRADE_COORD_V1");

    // =========================================================================
    // STATE
    // =========================================================================

    IERC20 public immutable paymentToken;

    mapping(address => bool) public registeredNPCs;
    mapping(address => string) public npcNames;
    mapping(address => mapping(bytes32 => uint256)) public inventory;
    mapping(address => mapping(bytes32 => bool)) public completedQuests;

    // =========================================================================
    // EVENTS
    // =========================================================================

    event NPCRegistered(address indexed npc, string name);
    event ItemPurchased(address indexed buyer, address indexed seller, bytes32 itemId, uint256 price);
    event QuestCompleted(address indexed player, bytes32 questId, uint256 reward);
    event TradeExecuted(address indexed party1, address indexed party2, bytes32 item1, bytes32 item2);

    // =========================================================================
    // CONSTRUCTOR
    // =========================================================================

    constructor(address _paymentToken) Ownable(msg.sender) {
        paymentToken = IERC20(_paymentToken);
    }

    // =========================================================================
    // ADMIN FUNCTIONS
    // =========================================================================

    function registerNPC(address npc, string calldata name) external onlyOwner {
        registeredNPCs[npc] = true;
        npcNames[npc] = name;
        emit NPCRegistered(npc, name);
    }

    // =========================================================================
    // OVERRIDE EXECUTION
    // =========================================================================

    function _executePayload(
        address[] memory participants,
        CoordinationPayload calldata payload,
        bytes calldata executionData
    ) internal override returns (bool success, bytes memory result) {
        require(executionData.length == 0, "ERC8001: executionData not allowed");

        if (payload.coordinationType == PURCHASE_COORD) {
            return _executePurchase(participants, payload);
        } else if (payload.coordinationType == QUEST_REWARD_COORD) {
            return _executeQuestReward(participants, payload);
        } else if (payload.coordinationType == TRADE_COORD) {
            return _executeTrade(participants, payload);
        }

        revert("Unknown coordination type");
    }

    function _executePurchase(address[] memory participants, CoordinationPayload calldata payload)
        internal
        returns (bool success, bytes memory result)
    {
        (address buyer, address seller, bytes32 itemId, uint256 price) =
            abi.decode(payload.coordinationData, (address, address, bytes32, uint256));

        // Verify both are participants (order-independent)
        require(_isParticipant(buyer, participants), "Buyer not participant");
        require(_isParticipant(seller, participants), "Seller not participant");
        require(registeredNPCs[seller], "Seller not registered NPC");

        paymentToken.safeTransferFrom(buyer, seller, price);
        inventory[buyer][itemId] += 1;

        emit ItemPurchased(buyer, seller, itemId, price);
        return (true, abi.encode(itemId, price));
    }

    function _executeQuestReward(address[] memory participants, CoordinationPayload calldata payload)
        internal
        returns (bool success, bytes memory result)
    {
        (address player, bytes32 questId, uint256 reward, bytes32 rewardItemId) =
            abi.decode(payload.coordinationData, (address, bytes32, uint256, bytes32));

        require(_isParticipant(player, participants), "Player not participant");
        require(!completedQuests[player][questId], "Quest already completed");

        completedQuests[player][questId] = true;

        if (reward > 0) {
            paymentToken.safeTransfer(player, reward);
        }

        if (rewardItemId != bytes32(0)) {
            inventory[player][rewardItemId] += 1;
        }

        emit QuestCompleted(player, questId, reward);
        return (true, abi.encode(questId, reward, rewardItemId));
    }

    function _executeTrade(address[] memory participants, CoordinationPayload calldata payload)
        internal
        returns (bool success, bytes memory result)
    {
        (address party1, address party2, bytes32 item1, bytes32 item2) =
            abi.decode(payload.coordinationData, (address, address, bytes32, bytes32));

        require(_isParticipant(party1, participants), "Party1 not participant");
        require(_isParticipant(party2, participants), "Party2 not participant");
        require(inventory[party1][item1] > 0, "Party1 doesn't own item1");
        require(inventory[party2][item2] > 0, "Party2 doesn't own item2");

        inventory[party1][item1] -= 1;
        inventory[party2][item2] -= 1;
        inventory[party1][item2] += 1;
        inventory[party2][item1] += 1;

        emit TradeExecuted(party1, party2, item1, item2);
        return (true, abi.encode(item1, item2));
    }

    // =========================================================================
    // VIEW FUNCTIONS
    // =========================================================================

    function getInventoryBalance(address player, bytes32 itemId) external view returns (uint256) {
        return inventory[player][itemId];
    }

    function isQuestCompleted(address player, bytes32 questId) external view returns (bool) {
        return completedQuests[player][questId];
    }

    function isRegisteredNPC(address npc) external view returns (bool) {
        return registeredNPCs[npc];
    }
}
