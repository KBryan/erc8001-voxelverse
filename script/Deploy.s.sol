// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/AgentCoordination.sol";
import "../src/VoxelVerseCoordination.sol";
import "../src/NPCAgent.sol";
import "../src/BoundedAgentExecutor.sol";
import "../src/BoundedVoxelVerse.sol";

/**
 * @title DeployVoxelVerse
 * @notice Deployment script for ERC-8001 VoxelVerse contracts
 *
 * Usage:
 *   forge script script/Deploy.s.sol:DeployVoxelVerse --rpc-url $RPC_URL --broadcast
 */
contract DeployVoxelVerse is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address usdcAddress = vm.envAddress("USDC_ADDRESS");
        address operatorAddress = vm.envOr("OPERATOR_ADDRESS", vm.addr(deployerPrivateKey));

        vm.startBroadcast(deployerPrivateKey);

        // Deploy base AgentCoordination (generic ERC-8001)
        AgentCoordination baseCoordination = new AgentCoordination();
        console.log("AgentCoordination deployed at:", address(baseCoordination));

        // Deploy VoxelVerse-specific coordination
        VoxelVerseCoordination voxelverse = new VoxelVerseCoordination(usdcAddress);
        console.log("VoxelVerseCoordination deployed at:", address(voxelverse));

        // Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory deployed at:", address(npcFactory));

        // Deploy NPCs
        address merchant = npcFactory.deployNPC("Merchant", "merchant", operatorAddress);
        address blacksmith = npcFactory.deployNPC("Blacksmith", "blacksmith", operatorAddress);
        address questGiver = npcFactory.deployNPC("Quest Giver", "quest_giver", operatorAddress);

        console.log("Merchant NPC deployed at:", merchant);
        console.log("Blacksmith NPC deployed at:", blacksmith);
        console.log("Quest Giver NPC deployed at:", questGiver);

        // Register NPCs in coordination contract
        voxelverse.registerNPC(merchant, "Merchant");
        voxelverse.registerNPC(blacksmith, "Blacksmith");
        voxelverse.registerNPC(questGiver, "Quest Giver");

        // Setup Merchant shop items
        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("potion_health"), 500000, 100); // 0.50 USDC
        merchantAgent.addShopItem(keccak256("potion_mana"), 750000, 100); // 0.75 USDC
        merchantAgent.addShopItem(keccak256("torch"), 250000, 200); // 0.25 USDC
        merchantAgent.addShopItem(keccak256("scroll_teleport"), 1000000, 50); // 1.00 USDC

        // Setup Blacksmith shop items
        NPCAgent blacksmithAgent = NPCAgent(payable(blacksmith));
        blacksmithAgent.addShopItem(keccak256("sword_iron"), 2000000, 20); // 2.00 USDC
        blacksmithAgent.addShopItem(keccak256("sword_steel"), 5000000, 10); // 5.00 USDC
        blacksmithAgent.addShopItem(keccak256("shield_iron"), 3000000, 15); // 3.00 USDC

        // Setup Quest Giver quests
        NPCAgent questGiverAgent = NPCAgent(payable(questGiver));
        questGiverAgent.addQuest(
            keccak256("quest_supplies"),
            "Supply Run",
            "Gather supplies from the forest",
            1500000, // 1.50 USDC reward
            keccak256("badge_supplier")
        );
        questGiverAgent.addQuest(
            keccak256("quest_ore"),
            "Ore Collection",
            "Find iron ore in the mines",
            3000000, // 3.00 USDC reward
            keccak256("badge_miner")
        );

        vm.stopBroadcast();

        // Log deployment info
        console.log("");
        console.log("=== ERC-8001 VoxelVerse Deployment Complete ===");
        console.log("Chain ID:", block.chainid);
        console.log("USDC:", usdcAddress);
        console.log("Operator:", operatorAddress);
        console.log("");
        console.log("Domain Separator:", vm.toString(baseCoordination.DOMAIN_SEPARATOR()));
    }
}

/**
 * @title DeployBoundedVoxelVerse
 * @notice Deploy full stack with bounded execution guardrails
 *
 * Usage:
 *   forge script script/Deploy.s.sol:DeployBoundedVoxelVerse --rpc-url $RPC_URL --broadcast
 */
contract DeployBoundedVoxelVerse is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        address usdcAddress = vm.envAddress("USDC_ADDRESS");
        address guardian = vm.envOr("GUARDIAN_ADDRESS", deployer);
        address governance = vm.envOr("GOVERNANCE_ADDRESS", deployer);
        address recovery = vm.envOr("RECOVERY_ADDRESS", deployer);

        vm.startBroadcast(deployerPrivateKey);

        // Generate initial policy root (empty policy - must be updated before use)
        // In production: generate proper Merkle root off-chain
        bytes32 initialPolicyRoot = keccak256("EMPTY_POLICY_V1");

        // Deploy BoundedAgentExecutor
        BoundedAgentExecutor executor = new BoundedAgentExecutor(
            governance, guardian, recovery, initialPolicyRoot, new BoundedAgentExecutor.InitialBudget[](0)
        );
        console.log("BoundedAgentExecutor deployed at:", address(executor));

        // Deploy BoundedVoxelVerse
        BoundedVoxelVerse voxelverse = new BoundedVoxelVerse(usdcAddress, address(executor));
        console.log("BoundedVoxelVerse deployed at:", address(voxelverse));

        // Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory deployed at:", address(npcFactory));

        // Deploy Merchant NPC
        address merchant = npcFactory.deployNPC("Merchant", "merchant", deployer);
        console.log("Merchant NPC deployed at:", merchant);

        // Register NPC
        voxelverse.registerNPC(merchant, "Merchant");

        // Setup shop items
        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("potion_health"), 500000, 100);
        merchantAgent.addShopItem(keccak256("potion_mana"), 750000, 100);
        merchantAgent.addShopItem(keccak256("torch"), 250000, 200);

        // Budget raises are timelocked: queue it now (governance must be the broadcaster),
        // then call applyBudget(merchant, usdc, 10_000e6) once TIMELOCK_DELAY has passed.
        if (governance == deployer) {
            executor.queueBudget(merchant, usdcAddress, 10000 * 1e6);
        }

        vm.stopBroadcast();

        console.log("");
        console.log("=== Bounded VoxelVerse Deployment Complete ===");
        console.log("Chain ID:", block.chainid);
        console.log("USDC:", usdcAddress);
        console.log("Governance:", governance);
        console.log("Guardian:", guardian);
        console.log("");
        console.log("Policy Root:", vm.toString(initialPolicyRoot));
        console.log("Policy Epoch:", executor.policyEpoch());
        console.log("");
        console.log("IMPORTANT: Update policy root with proper Merkle tree before use!");
        console.log("Policy Leaf Domain:", vm.toString(executor.getPolicyLeafDomain()));
    }
}

/**
 * @title DeployTestnet
 * @notice Deploy to testnet with mock USDC (basic version)
 */
contract DeployTestnet is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        vm.startBroadcast(deployerPrivateKey);

        // Deploy mock USDC for testing
        MockUSDC usdc = new MockUSDC();
        console.log("MockUSDC deployed at:", address(usdc));

        // Deploy VoxelVerse coordination
        VoxelVerseCoordination voxelverse = new VoxelVerseCoordination(address(usdc));
        console.log("VoxelVerseCoordination deployed at:", address(voxelverse));

        // Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory deployed at:", address(npcFactory));

        // Deploy a test Merchant NPC
        address merchant = npcFactory.deployNPC("Merchant", "merchant", deployer);
        console.log("Merchant NPC deployed at:", merchant);

        // Register in coordination
        voxelverse.registerNPC(merchant, "Merchant");

        // Add shop items
        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("potion_health"), 500000, 100);
        merchantAgent.addShopItem(keccak256("torch"), 250000, 200);

        // Mint test tokens
        usdc.mint(deployer, 10000 * 1e6); // 10,000 USDC
        usdc.mint(merchant, 1000 * 1e6); // 1,000 USDC for NPC treasury
        console.log("Minted test USDC");

        vm.stopBroadcast();

        console.log("");
        console.log("=== Testnet Deployment Complete ===");
        console.log("Deployer:", deployer);
        console.log("Use these addresses in your frontend config");
    }
}

/**
 * @title DeployBoundedTestnet
 * @notice Deploy bounded stack to testnet with mock USDC
 */
contract DeployBoundedTestnet is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        vm.startBroadcast(deployerPrivateKey);

        // Deploy mock USDC
        MockUSDC usdc = new MockUSDC();
        console.log("MockUSDC deployed at:", address(usdc));

        // Compute initial policy root for merchant
        // Leaf: executor.policyLeaf(target, asset, maxAmount, selector, calldataHash)
        bytes32 policyLeafDomain = keccak256("POLICY_LEAF_V2");

        // We'll set a placeholder and update after deployment
        bytes32 initialPolicyRoot = keccak256("TESTNET_POLICY_V1");

        // Deploy executor (with the deployer's budget, which is known before deployment)
        BoundedAgentExecutor.InitialBudget[] memory budgets = new BoundedAgentExecutor.InitialBudget[](1);
        budgets[0] = BoundedAgentExecutor.InitialBudget(deployer, address(usdc), 1000 * 1e6); // 1000 USDC / 24h
        BoundedAgentExecutor executor = new BoundedAgentExecutor(
            deployer, // governance
            deployer, // guardian
            deployer, // recovery
            initialPolicyRoot,
            budgets
        );
        console.log("BoundedAgentExecutor deployed at:", address(executor));

        // Deploy bounded game
        BoundedVoxelVerse voxelverse = new BoundedVoxelVerse(address(usdc), address(executor));
        console.log("BoundedVoxelVerse deployed at:", address(voxelverse));

        // Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory deployed at:", address(npcFactory));

        // Deploy Merchant
        address merchant = npcFactory.deployNPC("Merchant", "merchant", deployer);
        console.log("Merchant NPC deployed at:", merchant);

        // Register NPC
        voxelverse.registerNPC(merchant, "Merchant");

        // Setup shop
        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("potion_health"), 500000, 100);

        // The merchant is deployed after the executor, so its budget goes through the timelock
        executor.queueBudget(merchant, address(usdc), 1000 * 1e6);

        // Mint test tokens
        usdc.mint(deployer, 10000 * 1e6);
        usdc.mint(address(executor), 5000 * 1e6); // Fund executor for transfers
        usdc.mint(merchant, 1000 * 1e6);

        vm.stopBroadcast();

        console.log("");
        console.log("=== Bounded Testnet Deployment Complete ===");
        console.log("Deployer / Governance / Guardian:", deployer);
        console.log("");
        console.log("Policy Leaf Domain:", vm.toString(policyLeafDomain));
        console.log("Initial Policy Root:", vm.toString(initialPolicyRoot));
        console.log("");
        console.log("Next steps:");
        console.log("1. Generate proper Merkle tree with generatePolicyTree.ts");
        console.log("2. Queue policy update: executor.queuePolicyUpdate(newRoot)");
        console.log("3. Wait 2 days, then: executor.activatePolicy(newRoot), executor.applyBudget(merchant, usdc, 1000e6)");
    }
}

/**
 * @title MockUSDC
 * @notice Simple mock USDC for testing
 */
contract MockUSDC {
    string public constant name = "Mock USDC";
    string public constant symbol = "USDC";
    uint8 public constant decimals = 6;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

/**
 * @title UpdatePolicy
 * @notice Script to queue and activate policy updates
 *
 * Usage:
 *   POLICY_ROOT=0x... forge script script/Deploy.s.sol:UpdatePolicy --rpc-url $RPC_URL --broadcast
 */
contract UpdatePolicy is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address executorAddress = vm.envAddress("EXECUTOR_ADDRESS");
        bytes32 newPolicyRoot = vm.envBytes32("POLICY_ROOT");

        BoundedAgentExecutor executor = BoundedAgentExecutor(payable(executorAddress));

        vm.startBroadcast(deployerPrivateKey);

        uint256 readyAt = executor.readyAt(executor.policyOpId(newPolicyRoot));

        if (readyAt == 0) {
            executor.queuePolicyUpdate(newPolicyRoot);
            console.log("Policy update queued");
            console.log("New root:", vm.toString(newPolicyRoot));
            console.log("Activates at:", block.timestamp + executor.TIMELOCK_DELAY());
        } else if (block.timestamp >= readyAt) {
            executor.activatePolicy(newPolicyRoot);
            console.log("Policy activated!");
            console.log("New epoch:", executor.policyEpoch());
        } else {
            console.log("Policy pending, activates at:", readyAt);
            console.log("Current time:", block.timestamp);
            console.log("Wait", readyAt - block.timestamp, "seconds");
        }

        vm.stopBroadcast();
    }
}
