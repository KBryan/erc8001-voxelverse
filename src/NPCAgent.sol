// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "../lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

/**
 * @title NPCAgent
 * @notice ERC-1271 compatible smart contract agent for VoxelVerse NPCs
 * @dev Allows NPCs to participate in ERC-8001 coordination as smart contract signers
 * @author Kwame Bryan (@KBryan)
 *
 * Each NPC in the game is deployed as an NPCAgent contract that can:
 * - Sign ERC-8001 intents via ERC-1271
 * - Hold inventory items
 * - Receive payments for shop sales
 * - Be operated by a backend signer
 */
contract NPCAgent is Ownable {
    // =========================================================================
    // CONSTANTS
    // =========================================================================

    // ERC-1271 magic value for valid signature
    bytes4 public constant ERC1271_MAGIC_VALUE = 0x1626ba7e;

    // =========================================================================
    // STATE
    // =========================================================================

    string public npcName;
    string public npcType; // "merchant", "blacksmith", "quest_giver"

    // Operator who can sign on behalf of this NPC
    address public operator;

    // Inventory: itemId => quantity
    mapping(bytes32 => uint256) public inventory;

    // Shop items: itemId => price (in payment token decimals)
    mapping(bytes32 => uint256) public shopPrices;
    bytes32[] public shopItems;

    // Quests offered by this NPC
    mapping(bytes32 => Quest) public quests;
    bytes32[] public questIds;

    struct Quest {
        string name;
        string description;
        uint256 reward;
        bytes32 rewardItemId;
        bool active;
    }

    // =========================================================================
    // EVENTS
    // =========================================================================

    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event ItemAdded(bytes32 indexed itemId, uint256 price, uint256 quantity);
    event ItemSold(bytes32 indexed itemId, address indexed buyer, uint256 price);
    event QuestAdded(bytes32 indexed questId, string name, uint256 reward);
    event QuestCompleted(bytes32 indexed questId, address indexed player);

    // =========================================================================
    // CONSTRUCTOR
    // =========================================================================

    constructor(string memory _name, string memory _npcType, address _operator) Ownable(msg.sender) {
        npcName = _name;
        npcType = _npcType;
        operator = _operator;
    }

    // =========================================================================
    // ERC-1271 SIGNATURE VALIDATION
    // =========================================================================

    /**
     * @notice Validates signatures for ERC-8001 coordination
     * @dev Implements ERC-1271 - allows operator to sign on behalf of NPC
     * @param hash The hash that was signed
     * @param signature The signature to validate
     * @return magicValue ERC1271_MAGIC_VALUE if valid, 0x00000000 otherwise
     */
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        // EIP-712 digests are recovered directly (no eth_sign prefix)
        (address recovered, ECDSA.RecoverError error,) = ECDSA.tryRecover(hash, signature);

        if (error == ECDSA.RecoverError.NoError && (recovered == operator || recovered == owner())) {
            return ERC1271_MAGIC_VALUE;
        }

        return bytes4(0);
    }

    // =========================================================================
    // OPERATOR MANAGEMENT
    // =========================================================================

    function setOperator(address _operator) external onlyOwner {
        emit OperatorUpdated(operator, _operator);
        operator = _operator;
    }

    modifier onlyOperatorOrOwner() {
        require(msg.sender == operator || msg.sender == owner(), "Not authorized");
        _;
    }

    // =========================================================================
    // SHOP MANAGEMENT
    // =========================================================================

    /**
     * @notice Add or update a shop item
     * @param itemId Unique identifier for the item
     * @param price Price in payment token (e.g., USDC with 6 decimals)
     * @param quantity Initial inventory quantity
     */
    function addShopItem(bytes32 itemId, uint256 price, uint256 quantity) external onlyOperatorOrOwner {
        if (shopPrices[itemId] == 0) {
            shopItems.push(itemId);
        }
        shopPrices[itemId] = price;
        inventory[itemId] = quantity;

        emit ItemAdded(itemId, price, quantity);
    }

    /**
     * @notice Update inventory quantity
     */
    function setInventory(bytes32 itemId, uint256 quantity) external onlyOperatorOrOwner {
        inventory[itemId] = quantity;
    }

    /**
     * @notice Update item price
     */
    function setPrice(bytes32 itemId, uint256 price) external onlyOperatorOrOwner {
        shopPrices[itemId] = price;
    }

    /**
     * @notice Called when an item is sold through ERC-8001 coordination
     * @dev Can be called by the coordination contract
     */
    function recordSale(bytes32 itemId, address buyer, uint256 price) external onlyOperatorOrOwner {
        require(inventory[itemId] > 0, "Out of stock");
        inventory[itemId] -= 1;
        emit ItemSold(itemId, buyer, price);
    }

    /**
     * @notice Get all shop items with prices
     */
    function getShopItems()
        external
        view
        returns (bytes32[] memory itemIds, uint256[] memory prices, uint256[] memory quantities)
    {
        uint256 len = shopItems.length;
        itemIds = new bytes32[](len);
        prices = new uint256[](len);
        quantities = new uint256[](len);

        for (uint256 i = 0; i < len; i++) {
            itemIds[i] = shopItems[i];
            prices[i] = shopPrices[shopItems[i]];
            quantities[i] = inventory[shopItems[i]];
        }
    }

    // =========================================================================
    // QUEST MANAGEMENT
    // =========================================================================

    /**
     * @notice Add a quest that this NPC offers
     */
    function addQuest(
        bytes32 questId,
        string calldata name,
        string calldata description,
        uint256 reward,
        bytes32 rewardItemId
    ) external onlyOperatorOrOwner {
        quests[questId] = Quest({
            name: name, description: description, reward: reward, rewardItemId: rewardItemId, active: true
        });
        questIds.push(questId);

        emit QuestAdded(questId, name, reward);
    }

    /**
     * @notice Deactivate a quest
     */
    function setQuestActive(bytes32 questId, bool active) external onlyOperatorOrOwner {
        quests[questId].active = active;
    }

    /**
     * @notice Get all active quests
     */
    function getActiveQuests()
        external
        view
        returns (bytes32[] memory ids, string[] memory names, uint256[] memory rewards)
    {
        // Count active quests
        uint256 activeCount = 0;
        for (uint256 i = 0; i < questIds.length; i++) {
            if (quests[questIds[i]].active) activeCount++;
        }

        ids = new bytes32[](activeCount);
        names = new string[](activeCount);
        rewards = new uint256[](activeCount);

        uint256 j = 0;
        for (uint256 i = 0; i < questIds.length; i++) {
            if (quests[questIds[i]].active) {
                ids[j] = questIds[i];
                names[j] = quests[questIds[i]].name;
                rewards[j] = quests[questIds[i]].reward;
                j++;
            }
        }
    }

    // =========================================================================
    // RECEIVE PAYMENTS
    // =========================================================================

    /**
     * @notice Withdraw accumulated payments
     * @param token The ERC20 token to withdraw (address(0) for ETH)
     * @param to Recipient address
     * @param amount Amount to withdraw
     */
    function withdraw(address token, address to, uint256 amount) external onlyOwner {
        if (token == address(0)) {
            payable(to).transfer(amount);
        } else {
            // ERC20 transfer
            (bool success,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
            require(success, "Transfer failed");
        }
    }

    // Allow receiving ETH
    receive() external payable {}
}

/**
 * @title NPCFactory
 * @notice Factory for deploying NPC agents
 */
contract NPCFactory is Ownable {
    // =========================================================================
    // STATE
    // =========================================================================

    address[] public npcs;
    mapping(address => bool) public isNPC;
    mapping(string => address) public npcByName;

    // =========================================================================
    // EVENTS
    // =========================================================================

    event NPCDeployed(address indexed npc, string name, string npcType);

    // =========================================================================
    // CONSTRUCTOR
    // =========================================================================

    constructor() Ownable(msg.sender) {}

    // =========================================================================
    // FACTORY FUNCTIONS
    // =========================================================================

    /**
     * @notice Deploy a new NPC agent
     * @param name Display name for the NPC
     * @param npcType Type of NPC (merchant, blacksmith, etc.)
     * @param operator Address that can sign for this NPC
     * @return npc Address of the deployed NPCAgent
     */
    function deployNPC(string calldata name, string calldata npcType, address operator)
        external
        onlyOwner
        returns (address npc)
    {
        NPCAgent agent = new NPCAgent(name, npcType, operator);
        agent.transferOwnership(msg.sender);

        npc = address(agent);
        npcs.push(npc);
        isNPC[npc] = true;
        npcByName[name] = npc;

        emit NPCDeployed(npc, name, npcType);
    }

    /**
     * @notice Get all deployed NPCs
     */
    function getAllNPCs() external view returns (address[] memory) {
        return npcs;
    }

    /**
     * @notice Get NPC count
     */
    function npcCount() external view returns (uint256) {
        return npcs.length;
    }
}
