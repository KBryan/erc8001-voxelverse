// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./IAgentCoordination.sol";

/**
 * @title AgentCoordination
 * @notice Reference implementation for ERC-8001 Agent Coordination Framework
 * @dev Minimal single-chain, multi-party coordination using EIP-712 attestations
 */
contract AgentCoordination is IAgentCoordination {
    // =========================================================================
    // EIP-712 DOMAIN (ERC-8001)
    // =========================================================================

    bytes32 private constant _EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    bytes32 private constant _NAME_HASH = keccak256(bytes("ERC-8001"));
    bytes32 private constant _VERSION_HASH = keccak256(bytes("1"));

    bytes32 public immutable DOMAIN_SEPARATOR;

    // =========================================================================
    // TYPEHASHES
    // =========================================================================

    // Keep your existing typehashes (strings must match exactly)
    bytes32 public constant AGENT_INTENT_TYPEHASH = keccak256(
        "AgentIntent(bytes32 payloadHash,uint64 expiry,uint64 nonce,address agentId,bytes32 coordinationType,uint256 coordinationValue,address[] participants)"
    );

    bytes32 public constant ACCEPTANCE_TYPEHASH = keccak256(
        "AcceptanceAttestation(bytes32 intentHash,address participant,uint64 nonce,uint64 expiry,bytes32 conditionsHash)"
    );

    // Deterministic payload hashing (recommended)
    bytes32 public constant COORDINATION_PAYLOAD_TYPEHASH = keccak256(
        "CoordinationPayload(bytes32 version,bytes32 coordinationType,bytes coordinationData,bytes32 conditionsHash,uint256 timestamp,bytes metadata)"
    );

    // =========================================================================
    // STORAGE
    // =========================================================================

    struct IntentState {
        Status status;
        address proposer;
        bytes32 payloadHash;
        uint64 expiry;

        address[] participants;
        address[] acceptedBy;

        mapping(address => bool) hasAccepted;
        mapping(address => uint64) acceptanceExpiry;
    }

    mapping(bytes32 => IntentState) private _intents;
    mapping(address => uint64) private _agentNonces;

    // Optional operator delegation registry (domain-specific)
    mapping(address => mapping(address => bool)) private _operators;

    // =========================================================================
    // CONSTRUCTOR
    // =========================================================================

    constructor() {
        DOMAIN_SEPARATOR =
            keccak256(abi.encode(_EIP712_DOMAIN_TYPEHASH, _NAME_HASH, _VERSION_HASH, block.chainid, address(this)));
    }

    // =========================================================================
    // ERC-8001 CORE
    // =========================================================================

    function proposeCoordination(
        AgentIntent calldata intent,
        bytes calldata signature,
        CoordinationPayload calldata payload
    ) external returns (bytes32 intentHash) {
        // Validate expiry
        if (intent.expiry <= block.timestamp) revert ERC8001_ExpiredIntent();

        // Validate nonce
        if (intent.nonce <= _agentNonces[intent.agentId]) revert ERC8001_NonceTooLow();

        // Validate participants are sorted and unique
        if (!_isCanonical(intent.participants)) revert ERC8001_ParticipantsNotCanonical();

        // Validate agentId is in participants
        if (!_isParticipant(intent.agentId, intent.participants)) revert ERC8001_NotParticipant();

        // coordinationType must match between intent and payload
        if (payload.coordinationType != intent.coordinationType) revert ERC8001_CoordinationTypeMismatch();

        // Validate payload hash
        bytes32 computedPayloadHash = _payloadHash(payload);
        if (computedPayloadHash != intent.payloadHash) revert ERC8001_PayloadHashMismatch();

        // Compute intent struct hash (this is the intentHash in the spec)
        bytes32 intentStructHash = _agentIntentStructHash(intent);
        intentHash = intentStructHash;

        // Prevent duplicate intent creation
        if (_intents[intentHash].status != Status.None) revert ERC8001_IntentAlreadyExists();

        // Verify signature (full EIP-712 digest for initiator)
        bytes32 digest = _agentIntentDigest(intentStructHash);
        if (!_verifySignature(intent.agentId, digest, signature)) revert ERC8001_BadSignature();

        // Store intent
        IntentState storage state = _intents[intentHash];
        state.status = Status.Proposed;
        state.proposer = intent.agentId;
        state.payloadHash = intent.payloadHash;
        state.expiry = intent.expiry;

        // Copy participants
        state.participants = intent.participants;

        // Update agent nonce
        _agentNonces[intent.agentId] = intent.nonce;

        // Proposer automatically accepts
        state.hasAccepted[intent.agentId] = true;
        state.acceptanceExpiry[intent.agentId] = intent.expiry;
        state.acceptedBy.push(intent.agentId);

        // Ready immediately if single participant
        if (state.acceptedBy.length == state.participants.length) {
            state.status = Status.Ready;
        }

        emit CoordinationProposed(
            intentHash, intent.agentId, intent.coordinationType, intent.participants.length, intent.coordinationValue
        );
    }

    function acceptCoordination(bytes32 intentHash, AcceptanceAttestation calldata attestation)
        external
        returns (bool allAccepted)
    {
        IntentState storage state = _intents[intentHash];

        if (state.status == Status.None) revert ERC8001_IntentNotFound();
        if (state.status != Status.Proposed && state.status != Status.Ready) revert ERC8001_AlreadyExecuted();

        // Intent expiry
        if (state.expiry <= block.timestamp) revert ERC8001_ExpiredIntent();

        // Participant membership
        if (!_isParticipant(attestation.participant, state.participants)) revert ERC8001_NotParticipant();

        // Duplicate acceptance
        if (state.hasAccepted[attestation.participant]) revert ERC8001_DuplicateAcceptance();

        // Attestation expiry must be fresh now
        if (attestation.expiry <= block.timestamp) revert ERC8001_ExpiredAcceptance(attestation.participant);

        // Attestation must reference this intentHash (struct hash)
        if (attestation.intentHash != intentHash) revert ERC8001_BadSignature();

        // Verify attestation signature (over acceptance digest)
        bytes32 digest = _acceptanceDigest(attestation);
        if (!_verifyParticipantSignature(attestation.participant, digest, attestation.signature)) {
            revert ERC8001_BadSignature();
        }

        // Store acceptance
        state.hasAccepted[attestation.participant] = true;
        state.acceptanceExpiry[attestation.participant] = attestation.expiry;
        state.acceptedBy.push(attestation.participant);

        emit CoordinationAccepted(
            intentHash,
            attestation.participant,
            _acceptanceStructHash(attestation),
            state.acceptedBy.length,
            state.participants.length
        );

        // If all participants accepted, mark Ready
        if (state.acceptedBy.length == state.participants.length) {
            state.status = Status.Ready;
            return true;
        }

        return false;
    }

    function executeCoordination(bytes32 intentHash, CoordinationPayload calldata payload, bytes calldata executionData)
        external
        returns (bool success, bytes memory result)
    {
        IntentState storage state = _intents[intentHash];

        if (state.status == Status.None) revert ERC8001_IntentNotFound();
        if (state.status != Status.Ready) revert ERC8001_NotReady();

        // Intent expiry
        if (state.expiry <= block.timestamp) revert ERC8001_ExpiredIntent();

        // Validate payload hash matches what was proposed
        bytes32 computedPayloadHash = _payloadHash(payload);
        if (computedPayloadHash != state.payloadHash) revert ERC8001_PayloadHashMismatch();

        // executionData must match the payload's committed hash (if set)
        if (payload.conditionsHash != bytes32(0)) {
            if (keccak256(executionData) != payload.conditionsHash) {
                revert ERC8001_ExecutionDataHashMismatch();
            }
        }

        // Acceptance freshness at execute-time
        // Note: acceptedBy list is authoritative for who accepted
        for (uint256 i = 0; i < state.acceptedBy.length; i++) {
            address p = state.acceptedBy[i];
            if (state.acceptanceExpiry[p] <= block.timestamp) revert ERC8001_ExpiredAcceptance(p);
        }

        uint256 gasBefore = gasleft();
        (success, result) = _executePayload(state.participants, payload, executionData);
        uint256 gasUsed = gasBefore - gasleft();

        // Execution occurred (success or failure), so mark Executed
        state.status = Status.Executed;

        emit CoordinationExecuted(intentHash, msg.sender, success, gasUsed, result);
    }

    function cancelCoordination(bytes32 intentHash, string calldata reason) external {
        IntentState storage state = _intents[intentHash];

        if (state.status == Status.None) revert ERC8001_IntentNotFound();
        if (state.status == Status.Executed) revert ERC8001_AlreadyExecuted();

        // Only proposer can cancel before expiry
        if (block.timestamp < state.expiry) {
            if (msg.sender != state.proposer) revert ERC8001_NotProposer();
        }
        // Anyone can cancel after expiry

        state.status = Status.Cancelled;

        emit CoordinationCancelled(intentHash, msg.sender, reason, uint8(Status.Cancelled));
    }

    // =========================================================================
    // VIEW FUNCTIONS (ERC-8001 interface)
    // =========================================================================

    function getCoordinationStatus(bytes32 intentHash)
        external
        view
        returns (
            Status status,
            address proposer,
            address[] memory participants,
            address[] memory acceptedBy,
            uint256 expiry
        )
    {
        IntentState storage state = _intents[intentHash];

        if (state.status == Status.None) {
            return (Status.None, address(0), new address[](0), new address[](0), 0);
        }

        // Return stored status; downstream can interpret expiry as needed
        return (state.status, state.proposer, state.participants, state.acceptedBy, state.expiry);
    }

    function getRequiredAcceptances(bytes32 intentHash) external view returns (uint256) {
        IntentState storage state = _intents[intentHash];
        if (state.status == Status.None) return 0;
        return state.participants.length;
    }

    function getAgentNonce(address agent) external view returns (uint64) {
        return _agentNonces[agent];
    }

    // =========================================================================
    // OPTIONAL SDK HELPERS (do not change ERC-8001 interface)
    // =========================================================================

    function domainSeparator() external view returns (bytes32) {
        return DOMAIN_SEPARATOR;
    }

    /// @notice IAgentCoordinationPayload: the payload hash committed at proposal.
    function getPayloadHash(bytes32 intentHash) external view returns (bytes32) {
        return _intents[intentHash].payloadHash;
    }

    function hashPayload(CoordinationPayload calldata p) external pure returns (bytes32) {
        return _payloadHash(p);
    }

    function getIntentStructHash(AgentIntent calldata i) external pure returns (bytes32) {
        return _agentIntentStructHash(i);
    }

    function getIntentDigest(AgentIntent calldata i) external view returns (bytes32) {
        return _agentIntentDigest(_agentIntentStructHash(i));
    }

    function getAcceptanceStructHash(AcceptanceAttestation calldata a) external pure returns (bytes32) {
        return _acceptanceStructHash(a);
    }

    function getAcceptanceDigest(AcceptanceAttestation calldata a) external view returns (bytes32) {
        return _acceptanceDigest(a);
    }

    // =========================================================================
    // OPERATOR REGISTRY (optional)
    // =========================================================================

    function setOperator(address operator, bool allowed) external {
        _operators[msg.sender][operator] = allowed;
    }

    function isOperator(address agent, address operator) public view returns (bool) {
        return _operators[agent][operator];
    }

    // =========================================================================
    // INTERNAL: EXECUTION HOOK
    // =========================================================================

    function _executePayload(
        address[] memory participants,
        CoordinationPayload calldata payload,
        bytes calldata executionData
    ) internal virtual returns (bool success, bytes memory result) {
        participants;
        payload;
        executionData;
        return (true, bytes(""));
    }

    // =========================================================================
    // INTERNAL: HASHING
    // =========================================================================

    function _participantsHash(address[] memory ps) internal pure returns (bytes32) {
        // EIP-712 array hashing: keccak256(concat(encode(element)))
        bytes32[] memory encoded = new bytes32[](ps.length);
        for (uint256 i = 0; i < ps.length; i++) {
            encoded[i] = bytes32(uint256(uint160(ps[i])));
        }
        return keccak256(abi.encodePacked(encoded));
    }

    function _agentIntentStructHash(AgentIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AGENT_INTENT_TYPEHASH,
                intent.payloadHash,
                intent.expiry,
                intent.nonce,
                intent.agentId,
                intent.coordinationType,
                intent.coordinationValue,
                _participantsHash(intent.participants)
            )
        );
    }

    // intentHash in the spec is the struct hash. Digest signs over the struct hash.
    function _agentIntentDigest(bytes32 intentStructHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, intentStructHash));
    }

    function _acceptanceStructHash(AcceptanceAttestation calldata a) internal pure returns (bytes32) {
        return
            keccak256(abi.encode(ACCEPTANCE_TYPEHASH, a.intentHash, a.participant, a.nonce, a.expiry, a.conditionsHash));
    }

    function _acceptanceDigest(AcceptanceAttestation calldata a) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, _acceptanceStructHash(a)));
    }

    function _payloadHash(CoordinationPayload calldata p) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                COORDINATION_PAYLOAD_TYPEHASH,
                p.version,
                p.coordinationType,
                keccak256(p.coordinationData),
                p.conditionsHash,
                p.timestamp,
                keccak256(p.metadata)
            )
        );
    }

    // =========================================================================
    // INTERNAL: SIGNATURE VERIFICATION
    // =========================================================================

    function _verifyParticipantSignature(address participant, bytes32 digest, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        // If participant is a contract, validate via ERC-1271
        if (participant.code.length > 0) {
            if (_isValidERC1271Signature(participant, digest, signature)) return true;

            // Optional: if you support operators for contract agents, allow an operator EOA signature
            address signer = _recoverSigner(digest, signature);
            if (signer != address(0) && isOperator(participant, signer)) return true;

            return false;
        }

        // EOA participant
        address recovered = _recoverSigner(digest, signature);
        return recovered == participant;
    }

    function _verifySignature(address signer, bytes32 digest, bytes calldata signature) internal view returns (bool) {
        // If signer is a contract, use ERC-1271 regardless of signature length
        if (signer.code.length > 0) {
            return _isValidERC1271Signature(signer, digest, signature);
        }

        // For EOA, support both 64-byte (EIP-2098) and 65-byte signatures
        address recovered = _recoverSigner(digest, signature);
        return recovered == signer;
    }

    function _isValidERC1271Signature(address signer, bytes32 digest, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        // IERC1271.isValidSignature(bytes32,bytes) selector
        bytes4 selector = bytes4(keccak256("isValidSignature(bytes32,bytes)"));
        bytes4 magicValue = 0x1626ba7e;

        (bool ok, bytes memory ret) = signer.staticcall(abi.encodeWithSelector(selector, digest, signature));
        if (!ok || ret.length < 4) return false;

        return abi.decode(ret, (bytes4)) == magicValue;
    }

    function _recoverSigner(bytes32 digest, bytes calldata signature) internal pure returns (address) {
        if (signature.length == 65) {
            bytes32 r;
            bytes32 s;
            uint8 v;
            assembly {
                r := calldataload(signature.offset)
                s := calldataload(add(signature.offset, 32))
                v := byte(0, calldataload(add(signature.offset, 64)))
            }

            // Enforce low-s malleability rule
            if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
                return address(0);
            }
            if (v < 27) v += 27;

            return ecrecover(digest, v, r, s);
        }

        // EIP-2098 (64-byte compact sig)
        if (signature.length == 64) {
            bytes32 r;
            bytes32 vs;
            assembly {
                r := calldataload(signature.offset)
                vs := calldataload(add(signature.offset, 32))
            }

            bytes32 s = vs & bytes32(0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff);
            uint8 v = uint8(uint256(vs >> 255)) + 27;

            // Enforce low-s malleability rule
            if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
                return address(0);
            }

            return ecrecover(digest, v, r, s);
        }

        return address(0);
    }

    // =========================================================================
    // INTERNAL: CANONICALISATION / MEMBERSHIP
    // =========================================================================

    function _isCanonical(address[] calldata ps) internal pure returns (bool) {
        if (ps.length == 0) return false;
        for (uint256 i = 1; i < ps.length; i++) {
            if (uint160(ps[i - 1]) >= uint160(ps[i])) return false;
        }
        return true;
    }

    function _isParticipant(address p, address[] memory ps) internal pure returns (bool) {
        for (uint256 i = 0; i < ps.length; i++) {
            if (ps[i] == p) return true;
        }
        return false;
    }
}
