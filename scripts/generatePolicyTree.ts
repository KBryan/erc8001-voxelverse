/**
 * Policy Tree Generator for BoundedAgentExecutor
 * 
 * This script helps generate Merkle trees for policy management.
 * Policies define what (target, asset, maxAmount, selector, calldataHash) combinations are allowed.
 *
 * IMPORTANT: Leaf encoding uses a domain tag for schema versioning, and matches
 * BoundedAgentExecutor.policyLeaf (OpenZeppelin StandardMerkleTree, double-hashed):
 *   keccak256(bytes.concat(keccak256(abi.encode(
 *       POLICY_LEAF_DOMAIN, target, asset, maxAmount, selector, calldataHash))))
 * where POLICY_LEAF_DOMAIN = keccak256("POLICY_LEAF_V2").
 *
 * selector: 4-byte function selector, or 0x00000000 for empty calldata (plain transfer).
 * calldataHash: keccak256 of the exact calldata to pin it, or bytes32(0) to leave the
 *   call's arguments free. Pin it for any token transfer/approve selector: free arguments
 *   there let the agent move the executor's whole balance of that token.
 * 
 * Usage:
 *   npm install @openzeppelin/merkle-tree ethers
 *   npx ts-node scripts/generatePolicyTree.ts
 */

import { StandardMerkleTree } from "@openzeppelin/merkle-tree";
import { ethers } from "ethers";

// =============================================================================
// CONSTANTS
// =============================================================================

// Must match BoundedAgentExecutor._POLICY_LEAF_DOMAIN
const POLICY_LEAF_DOMAIN = ethers.keccak256(ethers.toUtf8Bytes("POLICY_LEAF_V2"));

const EMPTY_SELECTOR = "0x00000000";
const EMPTY_CALLDATA_HASH = ethers.keccak256("0x");

// =============================================================================
// TYPES
// =============================================================================

interface PolicyEntry {
    target: string;      // Contract address
    asset: string;       // Token address (0x0 for ETH)
    singleTxLimit: string; // Max amount per tx (in wei/base units)
    selector: string;      // 4-byte selector, or EMPTY_SELECTOR for empty calldata
    calldataHash: string;  // keccak256(calldata) to pin it, or ethers.ZeroHash for free arguments
}

interface PolicyTree {
    root: string;
    entries: PolicyEntry[];
    tree: StandardMerkleTree<string[]>;
}

// =============================================================================
// POLICY DEFINITIONS
// =============================================================================

/**
 * Define your policy entries here.
 * Each entry specifies: (target contract, asset token, max single tx amount)
 */
const VOXELVERSE_POLICY: PolicyEntry[] = [
    // NPC Merchant - can receive USDC payments up to 1000 USDC
    {
        target: "0x0Aa7DB1b608A1223Fd06c2c5e5B6d7A1c86D9D6C", // Merchant NPC
        asset: "0xEBf355b07296238F95028d81A27bB4F29338E0A2",   // USDC
        singleTxLimit: ethers.parseUnits("1000", 6).toString(), // 1000 USDC
        selector: EMPTY_SELECTOR,
        calldataHash: EMPTY_CALLDATA_HASH
    },
    // NPC Merchant - smaller purchases
    {
        target: "0x0Aa7DB1b608A1223Fd06c2c5e5B6d7A1c86D9D6C",
        asset: "0xEBf355b07296238F95028d81A27bB4F29338E0A2",
        singleTxLimit: ethers.parseUnits("100", 6).toString(),  // 100 USDC
        selector: EMPTY_SELECTOR,
        calldataHash: EMPTY_CALLDATA_HASH
    },
    // NPC Merchant - micro purchases
    {
        target: "0x0Aa7DB1b608A1223Fd06c2c5e5B6d7A1c86D9D6C",
        asset: "0xEBf355b07296238F95028d81A27bB4F29338E0A2",
        singleTxLimit: ethers.parseUnits("10", 6).toString(),   // 10 USDC
        selector: EMPTY_SELECTOR,
        calldataHash: EMPTY_CALLDATA_HASH
    },
    // Quest rewards pool - ETH rewards up to 0.1 ETH
    {
        target: "0x0000000000000000000000000000000000000000", // ETH
        asset: "0x0000000000000000000000000000000000000000",
        singleTxLimit: ethers.parseEther("0.1").toString(),
        selector: EMPTY_SELECTOR,
        calldataHash: EMPTY_CALLDATA_HASH
    },
];

// =============================================================================
// TREE GENERATION
// =============================================================================

/**
 * Generate a Merkle tree from policy entries
 * Leaf encoding: abi.encode(POLICY_LEAF_DOMAIN, target, asset, singleTxLimit, selector, calldataHash)
 */
function generatePolicyTree(entries: PolicyEntry[]): PolicyTree {
    // Convert entries to array format for StandardMerkleTree
    // Include domain tag as first element for versioned encoding
    const values = entries.map(e => [POLICY_LEAF_DOMAIN, e.target, e.asset, e.singleTxLimit, e.selector, e.calldataHash]);
    
    // Create tree with leaf encoding matching Solidity struct
    const tree = StandardMerkleTree.of(values, ["bytes32", "address", "address", "uint256", "bytes4", "bytes32"]);
    
    return {
        root: tree.root,
        entries,
        tree
    };
}

/**
 * Get proof for a specific policy entry
 */
function getProof(
    tree: PolicyTree,
    target: string,
    asset: string,
    limit: string,
    selector: string = EMPTY_SELECTOR,
    calldataHash: string = EMPTY_CALLDATA_HASH
): string[] {
    for (const [i, v] of tree.tree.entries()) {
        // v = [domain tag, target, asset, limit, selector, calldataHash]
        if (v[1].toLowerCase() === target.toLowerCase() &&
            v[2].toLowerCase() === asset.toLowerCase() &&
            v[3] === limit &&
            v[4].toLowerCase() === selector.toLowerCase() &&
            v[5].toLowerCase() === calldataHash.toLowerCase()) {
            return tree.tree.getProof(i);
        }
    }
    
    throw new Error(`Entry not found: ${target}, ${asset}, ${limit}`);
}

/**
 * Find the best matching policy for a given (target, asset, amount)
 * Returns the smallest limit that covers the amount
 */
function findBestPolicy(
    tree: PolicyTree,
    target: string,
    asset: string,
    amount: bigint,
    calldata: string = "0x"
): { entry: PolicyEntry; proof: string[] } | null {
    const selector = ethers.dataLength(calldata) === 0 ? EMPTY_SELECTOR : ethers.dataSlice(calldata, 0, 4);
    const dataHash = ethers.keccak256(calldata);
    let bestMatch: { entry: PolicyEntry; proof: string[]; limit: bigint } | null = null;
    
    for (const [i, v] of tree.tree.entries()) {
        // v = [domain tag, target, asset, limit, selector, calldataHash]
        if (v[1].toLowerCase() === target.toLowerCase() &&
            v[2].toLowerCase() === asset.toLowerCase() &&
            v[4].toLowerCase() === selector.toLowerCase() &&
            (v[5] === ethers.ZeroHash || v[5].toLowerCase() === dataHash.toLowerCase())) {
            const limit = BigInt(v[3]);
            if (limit >= amount) {
                if (!bestMatch || limit < bestMatch.limit) {
                    bestMatch = {
                        entry: { target: v[1], asset: v[2], singleTxLimit: v[3], selector: v[4], calldataHash: v[5] },
                        proof: tree.tree.getProof(i),
                        limit
                    };
                }
            }
        }
    }
    
    return bestMatch ? { entry: bestMatch.entry, proof: bestMatch.proof } : null;
}

// =============================================================================
// EXPORT FUNCTIONS
// =============================================================================

/**
 * Export policy tree as JSON for contract deployment
 */
function exportPolicyJSON(tree: PolicyTree): string {
    return JSON.stringify({
        root: tree.root,
        entries: tree.entries,
        generatedAt: new Date().toISOString()
    }, null, 2);
}

/**
 * Generate Solidity-compatible proof array
 */
function formatProofForSolidity(proof: string[]): string {
    return `[${proof.map(p => `"${p}"`).join(", ")}]`;
}

// =============================================================================
// MAIN
// =============================================================================

function main() {
    console.log("=".repeat(60));
    console.log("Policy Tree Generator for BoundedAgentExecutor");
    console.log("=".repeat(60));
    console.log();
    console.log("Policy Leaf Domain Tag:", POLICY_LEAF_DOMAIN);
    console.log();

    // Generate tree
    const policyTree = generatePolicyTree(VOXELVERSE_POLICY);
    
    console.log("Policy Root:", policyTree.root);
    console.log();
    console.log("Entries:");
    policyTree.entries.forEach((e, i) => {
        console.log(`  [${i}] target: ${e.target}`);
        console.log(`       asset:  ${e.asset}`);
        console.log(`       limit:  ${e.singleTxLimit}`);
        console.log(`       selector: ${e.selector}  calldataHash: ${e.calldataHash}`);
    });
    console.log();

    // Example: Get proof for 100 USDC purchase
    const merchantNPC = "0x0Aa7DB1b608A1223Fd06c2c5e5B6d7A1c86D9D6C";
    const usdc = "0xEBf355b07296238F95028d81A27bB4F29338E0A2";
    const purchaseAmount = ethers.parseUnits("50", 6); // 50 USDC
    
    const bestPolicy = findBestPolicy(policyTree, merchantNPC, usdc, purchaseAmount);
    
    if (bestPolicy) {
        console.log("Best policy for 50 USDC purchase:");
        console.log("  Limit:", bestPolicy.entry.singleTxLimit);
        console.log("  Rule (maxAmount, calldataHash):", bestPolicy.entry.singleTxLimit, bestPolicy.entry.calldataHash);
        console.log("  Proof:", formatProofForSolidity(bestPolicy.proof));
    }
    
    console.log();
    console.log("=".repeat(60));
    console.log("Policy JSON:");
    console.log("=".repeat(60));
    console.log(exportPolicyJSON(policyTree));
}

// Export for use as module
export {
    POLICY_LEAF_DOMAIN,
    EMPTY_SELECTOR,
    EMPTY_CALLDATA_HASH,
    PolicyEntry,
    PolicyTree,
    generatePolicyTree,
    getProof,
    findBestPolicy,
    exportPolicyJSON,
    formatProofForSolidity
};

// Run if executed directly
main();
