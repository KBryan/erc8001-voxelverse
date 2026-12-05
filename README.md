# ERC-8001: Agent Coordination Framework

> Minimal, single-chain, multi-party agent coordination using EIP-712 attestations

> [!WARNING]
> These contracts have not been audited and are deployed on testnets only. Do not use them to hold
> real funds.

---

## Overview

This repository contains a **reference implementation and working on-chain demo** of
[ERC-8001](https://eips.ethereum.org/EIPS/eip-8001), the Agent Coordination Framework.

ERC-8001 enables multiple agents — including **players, NPCs, AI agents, and smart contracts** — to coordinate actions through a cryptographically verifiable lifecycle:

**propose → accept → execute**

All coordination is expressed through **signed intent**, **explicit acceptance**, and **on-chain execution**, with Ethereum acting as the neutral verifier.

This repo represents **Phase 1**: a structurally sound, production-aligned coordination primitive with a live demo.

---

## Live Demo (Base Sepolia)

The VoxelVerse demo showcases a **player purchasing an item from an NPC** using ERC-8001 coordination.

**Network:** Base Sepolia
**Chain ID:** 84532

### Deployed Contracts

| Contract           | Address                                      |
| ------------------ | -------------------------------------------- |
| Mock USDC          | `0x5411bc592B0C94B9e74b633F921eF58Fcb10A67a` |
| Agent Coordination | `0x425a9575f8046C6ecc1Bf0c286C881F07C65a020` |
| NPC Factory        | `0xF937efBcd23393215ACd169AA9E40187a772699b` |
| Merchant NPC       | `0x3c336360393cDA5eC87EaAe0075027345CC4B8A6` |

---

## Contracts

| Contract                     | Description                                    |
| ---------------------------- | ---------------------------------------------- |
| `IAgentCoordination.sol`     | ERC-8001 interface definition                  |
| `AgentCoordination.sol`      | Base reference implementation                  |
| `VoxelVerseCoordination.sol` | Game-specific execution logic                  |
| `NPCAgent.sol`               | On-chain NPC agent with operator-based signing |

---

## New: `NPCAgent`

`NPCAgent` introduces **first-class on-chain NPCs** into the ERC-8001 model.

An NPC is represented as a smart contract that:

* participates as an ERC-8001 agent
* can be listed as a coordination participant
* authorises actions via an **operator** (EOA or backend)

### Key Properties

* **ERC-1271 compatible**
  NPCs validate signatures through `isValidSignature`, allowing contract-based participation.

* **Operator model**
  Each NPC has a designated operator address that can sign intents and acceptances on its behalf.

* **Composable**
  NPCs can be factories, merchants, quest givers, or AI-driven agents without changing ERC-8001 itself.

This allows NPCs to act as **autonomous but accountable agents**, not passive contracts.

---

## Status Flow

```
None → Proposed → Ready → Executed
                      ↘ Cancelled
                      ↘ Expired
```

---

## Coordination Lifecycle

1. **Propose**
   An agent submits an `AgentIntent` signed using EIP-712.

2. **Accept**
   Each participant submits an `AcceptanceAttestation`.

3. **Ready**
   Once all participants accept, the intent becomes executable.

4. **Execute**
   Anyone may execute once Ready.

5. **Cancel / Expire**

    * Proposer may cancel before expiry
    * Anyone may cancel after expiry

---

## Core Data Structures

```solidity
struct AgentIntent {
    bytes32 payloadHash;
    uint64 expiry;
    uint64 nonce;
    address agentId;
    bytes32 coordinationType;
    uint256 coordinationValue;
    address[] participants;
}

struct AcceptanceAttestation {
    bytes32 intentHash;
    address participant;
    uint64 nonce;
    uint64 expiry;
    bytes32 conditionsHash;
    bytes signature;
}
```

---

## Payload Binding

Execution is bound to intent via a deterministic payload hash:

```solidity
function _payloadHash(CoordinationPayload calldata p) internal pure returns (bytes32) {
    return keccak256(
        abi.encode(
            p.version,
            p.coordinationType,
            keccak256(p.coordinationData),
            p.conditionsHash,
            p.timestamp,
            keccak256(p.metadata)
        )
    );
}
```

This guarantees:

* execution data cannot be altered
* off-chain intent matches on-chain execution
* no trusted coordinator is required

---

## Example: NPC Purchase Flow

1. Player proposes a purchase intent
2. Player auto-accepts as proposer
3. NPC accepts via operator signature
4. Coordination executes on-chain

```javascript
await coordination.proposeCoordination(intent, signature, payload);
await coordination.acceptCoordination(intentHash, attestation);
await coordination.executeCoordination(intentHash, payload, executionData);
```

---

## USDC in the Demo

The demo uses **Mock USDC** on Base Sepolia.

If the connected wallet has insufficient USDC, execution is blocked intentionally to demonstrate **real asset gating**.

Mint or transfer test USDC before running the demo.

---

## Installation

```bash
curl -L https://foundry.paradigm.xyz | bash
foundryup

forge install OpenZeppelin/openzeppelin-contracts
forge build
forge test
```

---

## Deployment

```bash
export PRIVATE_KEY=...
export RPC_URL=...

forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast
```

---

## EIP-712 Domain

```javascript
{
  name: "ERC-8001",
  version: "1",
  chainId: 84532,
  verifyingContract: coordinationAddress
}
```

---

## Security Considerations

* replay protection via domain + monotonic nonces
* participant canonicalisation
* EIP-2 / EIP-2098 signature hardening
* ERC-1271 support for contract agents
* expiry enforced at all stages

---

## Scope & Roadmap

**Current (Phase 1):**

* single-chain coordination
* explicit consent model
* NPCs as first-class agents

**Future (Phase 2):**

* encrypted payloads
* solver / agent routing
* AI-driven negotiation
* multi-chain coordination

---

## Author

Kwame Bryan
[@KBryan](https://github.com/KBryan)

---

## License

MIT
