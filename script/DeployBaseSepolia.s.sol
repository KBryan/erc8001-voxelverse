// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/AgentCoordination.sol";
import "../src/VoxelVerseCoordination.sol";
import "../src/NPCAgent.sol";
import "../src/BoundedAgentExecutor.sol";
import "../src/BoundedVoxelVerse.sol";
import "../src/BoundedVoxelVerseCoordination.sol";


function oneBudget(address agent, address asset, uint256 amount)
    pure
    returns (BoundedAgentExecutor.InitialBudget[] memory budgets)
{
    budgets = new BoundedAgentExecutor.InitialBudget[](1);
    budgets[0] = BoundedAgentExecutor.InitialBudget(agent, asset, amount);
}

/**
 * @title DeployBaseSepolia
 * @notice Deploy full ERC-8001 + Bounded Execution stack to Base Sepolia
 * 
 * Usage:
 *   export PRIVATE_KEY=0x...
 *   export BASE_SEPOLIA_RPC_URL=https://sepolia.base.org
 *   
 *   # Deploy with new MockUSDC:
 *   forge script script/DeployBaseSepolia.s.sol:DeployBaseSepolia --rpc-url $BASE_SEPOLIA_RPC_URL --broadcast --verify
 *   
 *   # Or use existing USDC:
 *   export USDC_ADDRESS=0x...
 *   forge script script/DeployBaseSepolia.s.sol:DeployWithExistingUSDC --rpc-url $BASE_SEPOLIA_RPC_URL --broadcast --verify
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

contract DeployBaseSepolia is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        console.log("=== Base Sepolia Deployment ===");
        console.log("Deployer:", deployer);
        console.log("Chain ID: 84532");
        console.log("");

        vm.startBroadcast(deployerPrivateKey);

        // 1. Deploy MockUSDC
        MockUSDC usdc = new MockUSDC();
        console.log("MockUSDC:", address(usdc));

        // 2. Generate initial policy root
        // For testing: simple placeholder. In production, generate proper Merkle tree.
        bytes32 policyLeafDomain = keccak256("POLICY_LEAF_V2");
        bytes32 initialPolicyRoot = keccak256("BASE_SEPOLIA_TESTNET_POLICY_V1");

        // 3. Deploy BoundedAgentExecutor (deployer budget set at construction; NPC budgets are
        //    deployed later, so they go through the timelock below)
        BoundedAgentExecutor executor = new BoundedAgentExecutor(
            deployer,  // governance
            deployer,  // guardian
            deployer,  // recovery
            initialPolicyRoot,
            oneBudget(deployer, address(usdc), 100000 * 1e6) // 100k USDC / 24h
        );
        console.log("BoundedAgentExecutor:", address(executor));

        // 4. Deploy BoundedVoxelVerse (simple bounded purchases, no ERC-8001)
        BoundedVoxelVerse voxelverse = new BoundedVoxelVerse(
            address(usdc),
            address(executor)
        );
        console.log("BoundedVoxelVerse:", address(voxelverse));

        // 5. Deploy standard VoxelVerseCoordination (ERC-8001, no bounded execution)
        VoxelVerseCoordination standardCoord = new VoxelVerseCoordination(address(usdc));
        console.log("VoxelVerseCoordination:", address(standardCoord));

        // 6. Deploy INTEGRATED BoundedVoxelVerseCoordination (ERC-8001 + bounded execution).
        //    It deploys its own BoundedCoordination for consensus; standardCoord stays separate.
        BoundedVoxelVerseCoordination integratedCoord = new BoundedVoxelVerseCoordination(
            address(executor),       // BoundedAgentExecutor for guardrails
            address(usdc)
        );
        console.log("BoundedVoxelVerseCoordination:", address(integratedCoord));
        console.log("  its BoundedCoordination:", address(integratedCoord.coordination()));

        // 7. Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory:", address(npcFactory));

        // 8. Deploy Merchant NPC
        address merchant = npcFactory.deployNPC("Merchant", "merchant", deployer);
        console.log("Merchant NPC:", merchant);

        // 9. Deploy Blacksmith NPC
        address blacksmith = npcFactory.deployNPC("Blacksmith", "blacksmith", deployer);
        console.log("Blacksmith NPC:", blacksmith);

        // 10. Register NPCs in ALL coordination contracts
        voxelverse.registerNPC(merchant, "Merchant");
        voxelverse.registerNPC(blacksmith, "Blacksmith");
        standardCoord.registerNPC(merchant, "Merchant");
        standardCoord.registerNPC(blacksmith, "Blacksmith");
        integratedCoord.registerNPC(merchant, "Merchant");
        integratedCoord.registerNPC(blacksmith, "Blacksmith");

        // 10. Setup Merchant shop
        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("health_potion"), 500000, 100);   // 0.50 USDC
        merchantAgent.addShopItem(keccak256("mana_potion"), 750000, 100);     // 0.75 USDC
        merchantAgent.addShopItem(keccak256("torch"), 250000, 200);            // 0.25 USDC
        merchantAgent.addShopItem(keccak256("scroll_teleport"), 1000000, 50); // 1.00 USDC

        // 11. Setup Blacksmith shop
        NPCAgent blacksmithAgent = NPCAgent(payable(blacksmith));
        blacksmithAgent.addShopItem(keccak256("iron_sword"), 2000000, 20);    // 2.00 USDC
        blacksmithAgent.addShopItem(keccak256("steel_sword"), 5000000, 10);   // 5.00 USDC
        blacksmithAgent.addShopItem(keccak256("iron_shield"), 3000000, 15);   // 3.00 USDC

        // 12. Queue NPC budgets (raises are timelocked; call applyBudget after TIMELOCK_DELAY)
        executor.queueBudget(merchant, address(usdc), 10000 * 1e6);    // 10k USDC / 24h
        executor.queueBudget(blacksmith, address(usdc), 10000 * 1e6);  // 10k USDC / 24h

        // 13. Mint test tokens
        usdc.mint(deployer, 100000 * 1e6);           // 100k USDC to deployer
        usdc.mint(merchant, 5000 * 1e6);             // 5k USDC to merchant treasury
        usdc.mint(blacksmith, 5000 * 1e6);           // 5k USDC to blacksmith treasury
        usdc.mint(address(executor), 10000 * 1e6);   // 10k USDC to executor for bounded transfers
        usdc.mint(address(voxelverse), 10000 * 1e6); // 10k USDC to voxelverse for quest rewards
        usdc.mint(address(integratedCoord), 10000 * 1e6); // 10k USDC to integrated coord for rewards

        vm.stopBroadcast();

        // Output deployment summary
        console.log("");
        console.log("=== Deployment Complete ===");
        console.log("");
        console.log("// Add to your .env or frontend config:");
        console.log("CHAIN_ID=84532");
        console.log(string.concat("USDC_ADDRESS=", vm.toString(address(usdc))));
        console.log(string.concat("BOUNDED_EXECUTOR=", vm.toString(address(executor))));
        console.log(string.concat("BOUNDED_VOXELVERSE=", vm.toString(address(voxelverse))));
        console.log(string.concat("VOXELVERSE_COORDINATION=", vm.toString(address(standardCoord))));
        console.log(string.concat("BOUNDED_COORDINATION=", vm.toString(address(integratedCoord))));
        console.log(string.concat("NPC_FACTORY=", vm.toString(address(npcFactory))));
        console.log(string.concat("MERCHANT_NPC=", vm.toString(merchant)));
        console.log(string.concat("BLACKSMITH_NPC=", vm.toString(blacksmith)));
        console.log(string.concat("OPERATOR_ADDRESS=", vm.toString(deployer)));
        console.log("");
        console.log("// Policy configuration:");
        console.log(string.concat("POLICY_LEAF_DOMAIN=", vm.toString(policyLeafDomain)));
        console.log(string.concat("INITIAL_POLICY_ROOT=", vm.toString(initialPolicyRoot)));
        console.log(string.concat("POLICY_EPOCH=", vm.toString(executor.policyEpoch())));
        console.log("");
        console.log("// Domain separators:");
        console.log(string.concat("VOXELVERSE_DOMAIN_SEPARATOR=", vm.toString(standardCoord.DOMAIN_SEPARATOR())));
        console.log(string.concat("EXECUTOR_DOMAIN_SEPARATOR=", vm.toString(executor.domainSeparator())));
        console.log("");
        console.log("Explorer: https://sepolia.basescan.org");
    }
}

contract DeployWithExistingUSDC is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        address usdcAddress = vm.envAddress("USDC_ADDRESS");

        console.log("=== Base Sepolia Deployment (Existing USDC) ===");
        console.log("Deployer:", deployer);
        console.log("USDC:", usdcAddress);
        console.log("");

        vm.startBroadcast(deployerPrivateKey);

        // Generate initial policy root
        bytes32 initialPolicyRoot = keccak256("BASE_SEPOLIA_TESTNET_POLICY_V1");

        // Deploy BoundedAgentExecutor
        BoundedAgentExecutor executor = new BoundedAgentExecutor(
            deployer,
            deployer,
            deployer, // recovery
            initialPolicyRoot,
            oneBudget(deployer, usdcAddress, 100000 * 1e6)
        );
        console.log("BoundedAgentExecutor:", address(executor));

        // Deploy BoundedVoxelVerse
        BoundedVoxelVerse voxelverse = new BoundedVoxelVerse(
            usdcAddress,
            address(executor)
        );
        console.log("BoundedVoxelVerse:", address(voxelverse));

        // Deploy VoxelVerseCoordination
        VoxelVerseCoordination standardCoord = new VoxelVerseCoordination(usdcAddress);
        console.log("VoxelVerseCoordination:", address(standardCoord));

        // Deploy NPC Factory
        NPCFactory npcFactory = new NPCFactory();
        console.log("NPCFactory:", address(npcFactory));

        // Deploy Merchant
        address merchant = npcFactory.deployNPC("Merchant", "merchant", deployer);
        console.log("Merchant NPC:", merchant);

        // Register and setup
        voxelverse.registerNPC(merchant, "Merchant");
        standardCoord.registerNPC(merchant, "Merchant");

        NPCAgent merchantAgent = NPCAgent(payable(merchant));
        merchantAgent.addShopItem(keccak256("health_potion"), 500000, 100);
        merchantAgent.addShopItem(keccak256("mana_potion"), 750000, 100);

        // Queue the merchant budget (timelocked; applyBudget after TIMELOCK_DELAY)
        executor.queueBudget(merchant, usdcAddress, 10000 * 1e6);

        vm.stopBroadcast();

        console.log("");
        console.log("=== Deployment Complete ===");
        console.log(string.concat("BOUNDED_EXECUTOR=", vm.toString(address(executor))));
        console.log(string.concat("BOUNDED_VOXELVERSE=", vm.toString(address(voxelverse))));
        console.log(string.concat("VOXELVERSE_COORDINATION=", vm.toString(address(standardCoord))));
        console.log(string.concat("NPC_FACTORY=", vm.toString(address(npcFactory))));
        console.log(string.concat("MERCHANT_NPC=", vm.toString(merchant)));
    }
}

/**
 * @title GeneratePolicyRoot
 * @notice Helper to generate a proper policy root for the deployed contracts
 * 
 * Usage:
 *   export MERCHANT_NPC=0x...
 *   export USDC_ADDRESS=0x...
 *   forge script script/DeployBaseSepolia.s.sol:GeneratePolicyRoot
 */
contract GeneratePolicyRoot is Script {
    function run() external view {
        address merchant = vm.envAddress("MERCHANT_NPC");
        address usdc = vm.envAddress("USDC_ADDRESS");

        console.log("=== Policy Leaf Generation (POLICY_LEAF_V2) ===");
        console.log("");

        // Plain USDC transfers to the merchant: empty calldata (selector 0), calldata pinned to empty
        bytes32 leaf100 = _leaf(merchant, usdc, 100 * 1e6);
        bytes32 leaf1000 = _leaf(merchant, usdc, 1000 * 1e6);
        bytes32 leaf10000 = _leaf(merchant, usdc, 10000 * 1e6);

        console.log("// Policy leaves for Merchant + USDC (maxAmount per call):");
        console.log(string.concat("LEAF_100_USDC=", vm.toString(leaf100)));
        console.log(string.concat("LEAF_1000_USDC=", vm.toString(leaf1000)));
        console.log(string.concat("LEAF_10000_USDC=", vm.toString(leaf10000)));
        console.log("");
        console.log("// Simple 2-leaf tree (100 + 1000 USDC limits), OpenZeppelin sorted-pair hashing:");
        bytes32 simpleRoot = leaf100 < leaf1000
            ? keccak256(abi.encodePacked(leaf100, leaf1000))
            : keccak256(abi.encodePacked(leaf1000, leaf100));
        console.log(string.concat("SIMPLE_POLICY_ROOT=", vm.toString(simpleRoot)));
        console.log("");
        console.log("// Use generatePolicyTree.ts for production Merkle trees");
    }

    function _leaf(address target, address asset, uint256 maxAmount) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(
                keccak256(abi.encode(keccak256("POLICY_LEAF_V2"), target, asset, maxAmount, bytes4(0), keccak256("")))
            )
        );
    }
}
