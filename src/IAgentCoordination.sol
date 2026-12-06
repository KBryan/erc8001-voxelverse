// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title IAgentCoordination
 * @notice ERC-8001: Agent Coordination Framework
 * @dev Minimal, single-chain, multi-party agent coordination using EIP-712 attestations
 * @author Kwame Bryan (@KBryan)
 */
interface IAgentCoordination {
    // =========================================================================
    // ENUMS
    // =========================================================================

    enum Status {
        None, // Default zero state (intent not found)
        Proposed, // Intent proposed, not all acceptances yet
        Ready, // All participants have accepted, intent executable
        Executed, // Intent successfully executed
        Cancelled, // Intent explicitly cancelled
        Expired // Intent expired before execution
    }

    // =========================================================================
    // STRUCTS
    // =========================================================================

    struct AgentIntent {
        bytes32 payloadHash; // keccak256(CoordinationPayload)
        uint64 expiry; // unix seconds; MUST be > block.timestamp at propose
        uint64 nonce; // per-agent nonce; MUST be > agentNonces[agentId]
        address agentId; // initiator and signer of the intent
        bytes32 coordinationType; // domain-specific type id
        uint256 coordinationValue; // informational in Core; modules MAY bind value
        address[] participants; // unique, ascending; MUST include agentId
    }

    struct CoordinationPayload {
        bytes32 version; // payload format id
        bytes32 coordinationType; // MUST equal AgentIntent.coordinationType
        bytes coordinationData; // opaque to Core
        bytes32 conditionsHash; // domain-specific
        uint256 timestamp; // creation time (informational)
        bytes metadata; // optional
    }

    struct AcceptanceAttestation {
        bytes32 intentHash; // getIntentHash(intent)
        address participant; // signer
        uint64 nonce; // optional in Core; see Nonces
        uint64 expiry; // acceptance validity; MUST be > now at accept and execute
        bytes32 conditionsHash; // participant constraints
        bytes signature; // ECDSA (65 or 64 bytes) or ERC-1271
    }

    // =========================================================================
    // EVENTS
    // =========================================================================

    event CoordinationProposed(
        bytes32 indexed intentHash,
        address indexed proposer,
        bytes32 coordinationType,
        uint256 participantCount,
        uint256 coordinationValue
    );

    event CoordinationAccepted(
        bytes32 indexed intentHash,
        address indexed participant,
        bytes32 acceptanceHash,
        uint256 acceptedCount,
        uint256 requiredCount
    );

    event CoordinationExecuted(
        bytes32 indexed intentHash, address indexed executor, bool success, uint256 gasUsed, bytes result
    );

    event CoordinationCancelled(
        bytes32 indexed intentHash, address indexed canceller, string reason, uint8 finalStatus
    );

    // =========================================================================
    // ERRORS
    // =========================================================================

    error ERC8001_NotProposer();
    error ERC8001_ExpiredIntent();
    error ERC8001_ExpiredAcceptance(address participant);
    error ERC8001_BadSignature();
    error ERC8001_NotParticipant();
    error ERC8001_DuplicateAcceptance();
    error ERC8001_ParticipantsNotCanonical();
    error ERC8001_NonceTooLow();
    error ERC8001_PayloadHashMismatch();
    error ERC8001_NotReady();
    error ERC8001_IntentNotFound();
    error ERC8001_AlreadyExecuted();
    error ERC8001_IntentAlreadyExists();
    error ERC8001_CoordinationTypeMismatch();
    error ERC8001_ExecutionDataHashMismatch();

    // =========================================================================
    // FUNCTIONS
    // =========================================================================

    function proposeCoordination(
        AgentIntent calldata intent,
        bytes calldata signature,
        CoordinationPayload calldata payload
    ) external returns (bytes32 intentHash);

    function acceptCoordination(bytes32 intentHash, AcceptanceAttestation calldata attestation)
        external
        returns (bool allAccepted);

    function executeCoordination(bytes32 intentHash, CoordinationPayload calldata payload, bytes calldata executionData)
        external
        returns (bool success, bytes memory result);

    function cancelCoordination(bytes32 intentHash, string calldata reason) external;

    function getCoordinationStatus(bytes32 intentHash)
        external
        view
        returns (
            Status status,
            address proposer,
            address[] memory participants,
            address[] memory acceptedBy,
            uint256 expiry
        );

    function getRequiredAcceptances(bytes32 intentHash) external view returns (uint256);

    function getAgentNonce(address agent) external view returns (uint64);
}

/**
 * @title IAgentCoordinationPayload
 * @notice Extension of this implementation, not part of the ERC-8001 interface: lets an external
 *         executor check a payload against the one every participant accepted.
 */
interface IAgentCoordinationPayload {
    /// @notice The payload hash committed when `intentHash` was proposed (zero if unknown).
    function getPayloadHash(bytes32 intentHash) external view returns (bytes32);

    function hashPayload(IAgentCoordination.CoordinationPayload calldata p) external pure returns (bytes32);
}
