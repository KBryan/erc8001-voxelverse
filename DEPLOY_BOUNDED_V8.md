# Bounded Execution Deployment (V8)

This guide deploys the complete ERC-8001 + BoundedAgentExecutor integration.

## What Gets Deployed

| Contract | Purpose |
|----------|---------|
| BoundedAgentExecutor | Execution guardrails (policy, budget, limits) |
| BoundedVoxelVerseCoordination | Integration layer (ERC-8001 → Bounded) |

## Prerequisites

Existing V7 contracts (already deployed):
- USDC: `0x1b075fAa8D7b86f2ccB2c87cC10b864271AA6fCd`
- VoxelVerseCoordination: `0xc5E3F06AbC4FD34Cc39D42b62064AA159CB4e8B5`
- Merchant NPC: `0x68781787951cA70f2D2B2B63dA6DA4C76d427483`
- Blacksmith NPC: `0xef9b836f672a4637cb0a8CD9D02b492bADc57Ef7`

## Deploy

```bash
cd erc8001-bounded

# Install deps
forge install OpenZeppelin/openzeppelin-contracts --no-commit
forge install foundry-rs/forge-std --no-commit

# Build
forge build

# Deploy V8 (bounded execution)
export PRIVATE_KEY=0x...
export BASE_SEPOLIA_RPC_URL=https://sepolia.base.org

forge script script/DeployBoundedV8.s.sol:DeployBoundedV8 \
  --rpc-url $BASE_SEPOLIA_RPC_URL \
  --broadcast \
  -vvv
```

## Output

The deployment will output:
1. Contract addresses
2. Policy root
3. Merkle proofs for test items (Health Potion, Strength Boost)

## Update Frontend

After deployment, update `erc8001Demo.js`:

```javascript
const DEPLOYED_CONTRACTS = {
    // ... existing v7 ...
    
    // V8 Bounded Executor
    BOUNDED_EXECUTOR_V8: '0x...',  // From deployment
    BOUNDED_COORDINATION_V8: '0x...',  // From deployment
    POLICY_ROOT_V8: '0x...',  // From deployment
    
    // Policy proofs
    POLICY_PROOFS: {
        // Health Potion (0.50 USDC)
        '0x68781787951ca70f2d2b2b63da6da4c76d427483-0x1b075faa8d7b86f2ccb2c87cc10b864271aa6fcd-500000': [
            '0x...'  // leaf1 hash from deployment
        ],
        // Strength Boost (2.50 USDC)
        '0x68781787951ca70f2d2b2b63da6da4c76d427483-0x1b075faa8d7b86f2ccb2c87cc10b864271aa6fcd-2500000': [
            '0x...'  // leaf0 hash from deployment
        ]
    }
};
```

## Test Bounded Execution

1. Open the game
2. Click on Merchant NPC
3. Select Health Potion (0.50 USDC) or Strength Boost (2.50 USDC)
4. The flow should show:
   - Step 1: proposeCoordination() - ERC-8001
   - Step 2: acceptCoordination() - ERC-8001
   - Step 3: executeBoundedCoordination() - **BOUNDED**
   - Step 4: Confirmed with guardrails

## Policy Tree

The V8 deployment uses a 2-leaf Merkle tree:

```
         Root
        /    \
    Leaf0    Leaf1
      |        |
   Health    Strength
   Potion    Boost
   0.50      2.50
```

Each leaf is computed as (OpenZeppelin `StandardMerkleTree`, double-hashed; see `BoundedAgentExecutor.policyLeaf`):
```
keccak256(bytes.concat(keccak256(abi.encode(
    POLICY_LEAF_DOMAIN, target, asset, maxAmount, selector, calldataHash))))
```

Where:
- POLICY_LEAF_DOMAIN = keccak256("POLICY_LEAF_V2")
- target = Merchant NPC
- asset = USDC
- maxAmount = per-call cap in 6 decimals (the call's amount must be `<=` it)
- selector = `0x00000000` (empty calldata: a plain transfer)
- calldataHash = `keccak256("")` (pins the calldata to empty; `bytes32(0)` would leave arguments free)

`execute` takes a `PolicyRule {maxAmount, calldataHash}` with the proof.

The signed payload names its `caller`, the only address that may submit it (for a game purchase, the
game contract), and a `context` the caller checks: `BoundedVoxelVerse.purchaseContext(itemId)`, or
`BoundedVoxelVerseCoordination.coordinationContext(intentHash)` / `purchaseContext(itemId)`.

`executeBoundedCoordination` takes the full ERC-8001 `CoordinationPayload` and only pays if its hash is
the one stored at proposal (`AgentCoordination.getPayloadHash`), its type is `PURCHASE_COORD_V1`, and
the paying agent is the buyer.

`BoundedVoxelVerseCoordination` deploys its own `BoundedCoordination` (read it from `coordination()`).
Agents propose and accept bounded purchases there, not on `VoxelVerseCoordination`. Only the game can
execute it, and the game executes it before paying, which re-checks every acceptance and marks the
coordination Executed: a coordination is paid for once, and no one else can use it up. Leave the
payload's `conditionsHash` at zero; the game executes with empty `executionData`.
The executor's EIP-712 domain version is `"3"`.

## Governance (V2)

- Budgets are per agent **and per asset**, over any 24 hours (hour buckets; the check spans the
  current hour plus the 24 before it). Budgets known at deploy time go in the constructor.
- Loosening is queued by `governance` and applied by anyone after `TIMELOCK_DELAY` (2 days):
  `queuePolicyUpdate`/`activatePolicy`, `queueBudget`/`applyBudget`, `queueUnpause`/`unpause`,
  `queueUnpauseAgent`/`unpauseAgent`, `queueRoles`/`applyRoles`.
- Restricting is immediate, by `governance` or `guardian`: `pause`, `pauseAgent`, `lowerBudget`,
  `revokeLeaf`, `cancel`. A pause cancels every queued loosening. Only governance can cancel a role change.
- Recovery: a sweep can only pay `recovery`, set in the constructor and changed through
  `queueRecovery`/`applyRecovery` (timelocked, guardian-cancellable; a change cancels queued sweeps).
  While globally paused, `governance` can `queueSweep(asset, amount)`; anyone applies `sweep` after
  2 days if the executor is still paused. It bypasses policy and budgets. The guardian can `cancel` it,
  and any new pause cancels it.

## Expanding the Policy Tree

To add more items, update `DeployBoundedV8.s.sol` with additional leaves and recompute the tree.

For production, use `scripts/generatePolicyTree.ts`, which handles larger trees with the OpenZeppelin Merkle tree library.
