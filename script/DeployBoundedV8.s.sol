// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "forge-std/console.sol";
import "../src/BoundedAgentExecutor.sol";
import "../src/BoundedVoxelVerseCoordination.sol";
import "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title DeployBoundedV8
 * @notice Deploys BoundedAgentExecutor with a simple policy tree
 * 
 * For testing, we use a 2-leaf tree:
 * - Leaf 0: Merchant + USDC + 0.50 USDC (Health Potion)
 * - Leaf 1: Merchant + USDC + 2.50 USDC (Strength Boost)
 * 
 * Root = hash(sorted(leaf0, leaf1))
 */
contract DeployBoundedV8 is Script {
    // V7 addresses
    address constant USDC = 0x1b075fAa8D7b86f2ccB2c87cC10b864271AA6fCd;
    address constant MERCHANT_NPC = 0x68781787951cA70f2D2B2B63dA6DA4C76d427483;
    address constant BLACKSMITH_NPC = 0xef9b836f672a4637cb0a8CD9D02b492bADc57Ef7;
    
    bytes32 constant POLICY_LEAF_DOMAIN = keccak256("POLICY_LEAF_V2");
    
    // Item prices (6 decimals)
    uint256 constant HEALTH_POTION_PRICE = 500000;      // 0.50 USDC
    uint256 constant STRENGTH_BOOST_PRICE = 2500000;    // 2.50 USDC

    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        
        console.log("=== Deploy Bounded V8 ===");
        console.log("Deployer:", deployer);
        console.log("Chain ID:", block.chainid);
        console.log();
        
        // Compute leaves
        // Leaf = (target, asset, maxAmount, selector, calldataHash): plain USDC transfers with empty
        // calldata, so selector is bytes4(0) and calldata is pinned to empty.
        bytes32 leaf0 = _leaf(MERCHANT_NPC, USDC, HEALTH_POTION_PRICE);
        bytes32 leaf1 = _leaf(MERCHANT_NPC, USDC, STRENGTH_BOOST_PRICE);
        
        console.log("Leaf 0 (Health Potion 0.50):", vm.toString(leaf0));
        console.log("Leaf 1 (Strength Boost 2.50):", vm.toString(leaf1));
        
        // OpenZeppelin convention: sort leaves before hashing
        bytes32 policyRoot;
        if (leaf0 < leaf1) {
            policyRoot = keccak256(abi.encodePacked(leaf0, leaf1));
        } else {
            policyRoot = keccak256(abi.encodePacked(leaf1, leaf0));
        }
        
        console.log("Policy Root:", vm.toString(policyRoot));
        console.log();
        
        // Verify proofs work
        bytes32[] memory proof0 = new bytes32[](1);
        proof0[0] = leaf1;
        bool verified0 = MerkleProof.verify(proof0, policyRoot, leaf0);
        console.log("Leaf 0 proof verified:", verified0);
        
        bytes32[] memory proof1 = new bytes32[](1);
        proof1[0] = leaf0;
        bool verified1 = MerkleProof.verify(proof1, policyRoot, leaf1);
        console.log("Leaf 1 proof verified:", verified1);
        console.log();
        
        require(verified0 && verified1, "Proof verification failed!");
        
        vm.startBroadcast(deployerPrivateKey);
        
        // 1. Deploy BoundedAgentExecutor
        BoundedAgentExecutor.InitialBudget[] memory budgets = new BoundedAgentExecutor.InitialBudget[](1);
        budgets[0] = BoundedAgentExecutor.InitialBudget(deployer, USDC, 1000 * 1e6); // 1000 USDC / 24h
        BoundedAgentExecutor executor = new BoundedAgentExecutor(
            deployer,    // governance
            deployer,    // guardian
            deployer,    // recovery
            policyRoot,  // computed policy root
            budgets
        );
        console.log("BoundedAgentExecutor:", address(executor));
        
        // 2. Deploy BoundedVoxelVerseCoordination (deploys its own BoundedCoordination for consensus)
        BoundedVoxelVerseCoordination boundedCoord = new BoundedVoxelVerseCoordination(
            address(executor),
            USDC
        );
        console.log("BoundedVoxelVerseCoordination:", address(boundedCoord));
        console.log("  its BoundedCoordination:", address(boundedCoord.coordination()));
        
        // 3. Register NPCs
        boundedCoord.registerNPC(MERCHANT_NPC, "Merchant");
        boundedCoord.registerNPC(BLACKSMITH_NPC, "Blacksmith");
        
        console.log("Agent budget: 1000 USDC per 24h (set at construction)");
        
        vm.stopBroadcast();
        
        console.log();
        console.log("=== Deployment Complete ===");
        console.log();
        console.log("// Frontend config:");
        console.log("BOUNDED_EXECUTOR_V8=", vm.toString(address(executor)));
        console.log("BOUNDED_COORDINATION_V8=", vm.toString(address(boundedCoord)));
        console.log("POLICY_ROOT=", vm.toString(policyRoot));
        console.log("POLICY_EPOCH=", executor.policyEpoch());
        console.log("EXECUTOR_DOMAIN_SEP=", vm.toString(executor.domainSeparator()));
        console.log();
        console.log("// Proofs for frontend:");
        console.log("// Health Potion (0.50 USDC) proof: [", vm.toString(leaf1), "]");
        console.log("// Strength Boost (2.50 USDC) proof: [", vm.toString(leaf0), "]");
        console.log();
        console.log("// Leaf computation:");
        console.log("POLICY_LEAF_DOMAIN=", vm.toString(POLICY_LEAF_DOMAIN));
        console.log("MERCHANT_NPC=", vm.toString(MERCHANT_NPC));
        console.log("USDC=", vm.toString(USDC));
    }

    function _leaf(address target, address asset, uint256 maxAmount) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(keccak256(abi.encode(POLICY_LEAF_DOMAIN, target, asset, maxAmount, bytes4(0), keccak256(""))))
        );
    }
}
