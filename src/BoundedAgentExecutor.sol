// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title BoundedAgentExecutor
 * @notice Trust-minimized execution layer for autonomous agents
 * @dev Enforces policy constraints, budgets, and asymmetric timelocked governance
 * @author Kwame Bryan (@KBryan)
 *
 * Authority model:
 * - `governance` (intended: a DAO executor or multisig) is the only role that can
 *   loosen anything. Every loosening is queued and waits TIMELOCK_DELAY:
 *   a new policy root, a budget increase, unpausing, and replacing either role.
 * - `governance` or `guardian` can restrict immediately: global pause, per-agent
 *   pause, lowering a budget, revoking a single policy leaf, and cancelling a
 *   queued loosening. The guardian can never grant, widen, or unpause.
 * - A pause (global or per-agent) cancels every queued loosening, so nothing
 *   approved before an incident can activate after it without being re-queued.
 * - Only governance can cancel a queued role change, so a guardian cannot block
 *   its own replacement.
 *
 * Recovery:
 * - `recovery` is the only address a sweep can pay. It is set at deployment and
 *   changed only by a queued loosening (queueRecovery/applyRecovery), which the
 *   guardian can cancel and any pause cancels.
 * - While globally paused, governance can queue a sweep of any amount of one asset
 *   to `recovery`. It waits TIMELOCK_DELAY and is applied by anyone, but only if
 *   the executor is still paused. The sweep id binds the recovery address, so
 *   changing `recovery` cancels every queued sweep. The guardian can cancel a sweep,
 *   and any new pause (global or per-agent) cancels it. Unpausing strands it: it
 *   cannot run until a new pause, which cancels it.
 * - A sweep ignores policy and budgets. A compromised governance must first move
 *   `recovery` to itself and then sweep: two queued steps, each visible on-chain and
 *   cancellable by the guardian for TIMELOCK_DELAY. Governance can still replace the
 *   guardian through queueRoles, which the guardian cannot cancel, so a hostile
 *   governance is slowed, not stopped, by this design.
 *
 * Limits:
 * - Budgets are per agent and per asset (address(0) = native ETH), in that
 *   asset's base units. Spend over any 24-hour period never exceeds the budget:
 *   the check covers the current hour bucket plus the 24 before it.
 * - Policy leaves are (target, asset, maxAmount, selector, calldataHash).
 *   `amount <= maxAmount`; the call's 4-byte selector must match (bytes4(0) means
 *   empty calldata, and calldata whose selector is 0x00000000 is rejected); a non-zero calldataHash pins the exact calldata, while zero
 *   leaves the call's arguments free. A leaf whose target is a token and whose
 *   selector is `transfer`/`approve` with free arguments delegates an unbounded
 *   transfer of the executor's balance of that token: pin calldataHash for those.
 *
 * Token assumptions:
 * - Only standard ERC-20 tokens are supported
 * - Fee-on-transfer and rebasing tokens are NOT supported
 *
 * Caller binding:
 * - The agent signs `payload.caller`, and only that address can submit the intent.
 *   Without it, anyone holding a signed intent could submit it directly and spend
 *   the agent's budget and nonce outside the contract it was meant for (for example,
 *   paying for an item that the game never credits).
 * - The agent also signs `payload.context`, which the executor does not interpret.
 *   The caller checks it against what it is about to do, such as which item it
 *   credits, so a third party calling the caller cannot change that either.
 *
 * Scope:
 * - Policy, budgets and roles are per deployment and per chain (the EIP-712
 *   domain binds chainid and this address). Nothing is synchronised across
 *   chains: an emergency action must be sent to each deployment.
 */
contract BoundedAgentExecutor {
    using ECDSA for bytes32;
    using SafeERC20 for IERC20;

    // =============================================================
    // ERRORS
    // =============================================================

    error IntentExpired();
    error InvalidNonce();
    error InvalidSignature();
    error InvalidPayload();
    error InvalidPolicyProof();
    error PolicyMismatch();
    error PolicyRootMismatch();
    error WrongCaller();
    error BudgetExceeded();
    error AmountAboveLimit();
    error CalldataMismatch();
    error MalformedCalldata();
    error LeafRevoked();
    error CallFailed();
    error TimelockActive();
    error NotQueued();
    error NotGovernance();
    error NotGovernanceOrGuardian();
    error ExecutionPaused();
    error AgentIsPaused();
    error NotPaused();
    error NotALowering();
    error ZeroAddress();
    error Reentrancy();

    // =============================================================
    // EVENTS
    // =============================================================

    event OpQueued(bytes32 indexed id, bytes32 indexed kind, uint256 readyAt);
    event OpCancelled(bytes32 indexed id, address indexed by);
    event PolicyQueued(bytes32 indexed newRoot, bytes32 indexed id, uint256 readyAt);
    event PolicyActivated(bytes32 indexed root, uint256 epoch);
    event LeafRevokedEvent(uint256 indexed epoch, bytes32 indexed leaf, address indexed by);
    event BudgetQueued(address indexed agent, address indexed asset, uint256 amount, bytes32 id, uint256 readyAt);
    event BudgetSet(address indexed agent, address indexed asset, uint256 amount, address indexed by);
    event Paused(address indexed by);
    event Unpaused();
    event AgentPaused(address indexed agent, address indexed by);
    event AgentUnpaused(address indexed agent);
    event RecoveryQueued(address indexed newRecovery, bytes32 id, uint256 readyAt);
    event RecoveryChanged(address indexed recovery);
    event SweepQueued(address indexed asset, address indexed to, uint256 amount, bytes32 id, uint256 readyAt);
    event Swept(address indexed asset, address indexed to, uint256 amount);
    event RolesQueued(address newGovernance, address newGuardian, uint256 readyAt);
    event RolesCancelled();
    event RolesChanged(address indexed governance, address indexed guardian);
    event IntentExecuted(
        address indexed agent, bytes32 indexed intentHash, address target, address asset, uint256 amount
    );

    // =============================================================
    // CONSTANTS
    // =============================================================

    uint256 public constant TIMELOCK_DELAY = 2 days;
    /// @dev Budget accounting granularity. The window check spans WINDOW_BUCKETS + 1 buckets.
    uint256 public constant BUCKET = 1 hours;
    uint256 public constant WINDOW_BUCKETS = 24;

    bytes32 private constant _POLICY_LEAF_DOMAIN = keccak256("POLICY_LEAF_V2");

    bytes32 public constant OP_POLICY = keccak256("OP_POLICY");
    bytes32 public constant OP_BUDGET = keccak256("OP_BUDGET");
    bytes32 public constant OP_UNPAUSE = keccak256("OP_UNPAUSE");
    bytes32 public constant OP_UNPAUSE_AGENT = keccak256("OP_UNPAUSE_AGENT");
    bytes32 public constant OP_SWEEP = keccak256("OP_SWEEP");
    bytes32 public constant OP_RECOVERY = keccak256("OP_RECOVERY");

    bytes32 private constant _DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    bytes32 private constant _BOUNDED_INTENT_TYPEHASH =
        keccak256("BoundedIntent(bytes32 payloadHash,uint64 expiry,uint64 nonce,address agentId,uint256 policyEpoch)");

    bytes32 private immutable _DOMAIN_SEPARATOR;

    // =============================================================
    // STORAGE
    // =============================================================

    address public governance;
    address public guardian;
    /// @notice The only address a sweep can pay.
    address public recovery;

    bytes32 public policyRoot;
    uint256 public policyEpoch;

    /// @notice Bumped by every pause. Queued loosening ops embed it, so a pause cancels them all.
    uint256 public restrictionEpoch;

    bool public paused;
    mapping(address => bool) public agentPaused;

    /// @notice policyEpoch => leaf => revoked. A new policy root starts with no revocations.
    mapping(uint256 => mapping(bytes32 => bool)) public leafRevoked;

    /// @notice Queued loosening op id => earliest time it may be applied (0 = not queued).
    mapping(bytes32 => uint256) public readyAt;

    address public pendingGovernance;
    address public pendingGuardian;
    uint256 public rolesReadyAt;

    mapping(address => uint64) public agentNonces;
    /// @notice agent => asset => max spend over any 24 hours, in the asset's base units.
    mapping(address => mapping(address => uint256)) public budget;
    /// @notice agent => asset => generation; bumped on every lowering, so it cancels a queued raise.
    mapping(address => mapping(address => uint256)) public budgetGeneration;
    /// @notice agent => asset => hour bucket => amount spent.
    mapping(address => mapping(address => mapping(uint256 => uint256))) public spentInBucket;

    uint256 private _lock = 1;

    // =============================================================
    // STRUCTS
    // =============================================================

    struct BoundedIntent {
        bytes32 payloadHash;
        uint64 expiry;
        uint64 nonce;
        address agentId;
        uint256 policyEpoch;
    }

    struct BoundedPayload {
        bytes32 policyRoot;
        address target;
        address asset;
        uint256 amount;
        bytes32 calldataHash;
        address caller; // the only address that may submit this intent
        bytes32 context; // opaque to the executor; checked by `caller`
    }

    /// @notice The policy-leaf fields not already carried by the payload and calldata.
    struct PolicyRule {
        uint256 maxAmount;
        bytes32 calldataHash; // bytes32(0) = arguments free (selector still enforced)
    }

    struct InitialBudget {
        address agent;
        address asset;
        uint256 amount;
    }

    // =============================================================
    // CONSTRUCTOR
    // =============================================================

    constructor(
        address _governance,
        address _guardian,
        address _recovery,
        bytes32 _initialPolicyRoot,
        InitialBudget[] memory _budgets
    ) {
        if (_governance == address(0) || _guardian == address(0) || _recovery == address(0)) revert ZeroAddress();
        governance = _governance;
        guardian = _guardian;
        recovery = _recovery;
        emit RecoveryChanged(_recovery);
        policyRoot = _initialPolicyRoot;
        policyEpoch = 1;

        for (uint256 i = 0; i < _budgets.length; i++) {
            budget[_budgets[i].agent][_budgets[i].asset] = _budgets[i].amount;
            emit BudgetSet(_budgets[i].agent, _budgets[i].asset, _budgets[i].amount, msg.sender);
        }

        _DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                _DOMAIN_TYPEHASH, keccak256("BoundedAgentExecutor"), keccak256("3"), block.chainid, address(this)
            )
        );
    }

    // =============================================================
    // MODIFIERS
    // =============================================================

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    modifier onlyRestrictor() {
        if (msg.sender != governance && msg.sender != guardian) revert NotGovernanceOrGuardian();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // =============================================================
    // IMMEDIATE RESTRICTIONS (governance or guardian)
    // =============================================================

    /// @notice Stop all execution. Cancels every queued loosening.
    function pause() external onlyRestrictor {
        paused = true;
        restrictionEpoch++;
        emit Paused(msg.sender);
    }

    /// @notice Stop one agent. Cancels every queued loosening.
    function pauseAgent(address agent) external onlyRestrictor {
        agentPaused[agent] = true;
        restrictionEpoch++;
        emit AgentPaused(agent, msg.sender);
    }

    /// @notice Lower an agent's budget for one asset. Cancels any queued raise for that pair.
    function lowerBudget(address agent, address asset, uint256 amount) external onlyRestrictor {
        if (amount >= budget[agent][asset]) revert NotALowering();
        budget[agent][asset] = amount;
        budgetGeneration[agent][asset]++;
        emit BudgetSet(agent, asset, amount, msg.sender);
    }

    /// @notice Disable one leaf of the current policy root.
    function revokeLeaf(bytes32 leaf) external onlyRestrictor {
        leafRevoked[policyEpoch][leaf] = true;
        emit LeafRevokedEvent(policyEpoch, leaf, msg.sender);
    }

    /// @notice Cancel a queued loosening (policy, budget raise, unpause, recovery change, sweep). Not role changes.
    function cancel(bytes32 id) external onlyRestrictor {
        if (readyAt[id] == 0) revert NotQueued();
        delete readyAt[id];
        emit OpCancelled(id, msg.sender);
    }

    // =============================================================
    // TIMELOCKED LOOSENING (queued by governance, applied by anyone)
    // =============================================================

    function queuePolicyUpdate(bytes32 newRoot) external onlyGovernance returns (bytes32 id) {
        id = policyOpId(newRoot);
        uint256 t = _queue(id, OP_POLICY);
        emit PolicyQueued(newRoot, id, t);
    }

    function activatePolicy(bytes32 newRoot) external {
        _consume(policyOpId(newRoot));
        policyRoot = newRoot;
        policyEpoch++;
        emit PolicyActivated(newRoot, policyEpoch);
    }

    function queueBudget(address agent, address asset, uint256 amount) external onlyGovernance returns (bytes32 id) {
        id = budgetOpId(agent, asset, amount);
        uint256 t = _queue(id, OP_BUDGET);
        emit BudgetQueued(agent, asset, amount, id, t);
    }

    function applyBudget(address agent, address asset, uint256 amount) external {
        _consume(budgetOpId(agent, asset, amount));
        budget[agent][asset] = amount;
        emit BudgetSet(agent, asset, amount, msg.sender);
    }

    function queueUnpause() external onlyGovernance returns (bytes32 id) {
        if (!paused) revert NotPaused();
        id = unpauseOpId();
        _queue(id, OP_UNPAUSE);
    }

    function unpause() external {
        _consume(unpauseOpId());
        paused = false;
        emit Unpaused();
    }

    function queueUnpauseAgent(address agent) external onlyGovernance returns (bytes32 id) {
        if (!agentPaused[agent]) revert NotPaused();
        id = unpauseAgentOpId(agent);
        _queue(id, OP_UNPAUSE_AGENT);
    }

    function unpauseAgent(address agent) external {
        _consume(unpauseAgentOpId(agent));
        agentPaused[agent] = false;
        emit AgentUnpaused(agent);
    }

    /// @notice Queue replacing the recovery address. Applying it cancels every queued sweep.
    function queueRecovery(address newRecovery) external onlyGovernance returns (bytes32 id) {
        if (newRecovery == address(0)) revert ZeroAddress();
        id = recoveryOpId(newRecovery);
        uint256 t = _queue(id, OP_RECOVERY);
        emit RecoveryQueued(newRecovery, id, t);
    }

    function applyRecovery(address newRecovery) external {
        _consume(recoveryOpId(newRecovery));
        recovery = newRecovery;
        emit RecoveryChanged(newRecovery);
    }

    /// @notice Queue moving `amount` of `asset` (address(0) = native ETH) to `recovery`. Only while globally paused.
    function queueSweep(address asset, uint256 amount) external onlyGovernance returns (bytes32 id) {
        if (!paused) revert NotPaused();
        id = sweepOpId(asset, amount);
        uint256 t = _queue(id, OP_SWEEP);
        emit SweepQueued(asset, recovery, amount, id, t);
    }

    /// @notice Apply a queued sweep. Bypasses policy and budgets; reverts unless still paused.
    function sweep(address asset, uint256 amount) external nonReentrant {
        if (!paused) revert NotPaused();
        _consume(sweepOpId(asset, amount));
        address to = recovery;
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert CallFailed();
        } else {
            IERC20(asset).safeTransfer(to, amount);
        }
        emit Swept(asset, to, amount);
    }

    /// @notice Replace both roles (pass the current address to keep one). Only governance can cancel.
    function queueRoles(address newGovernance, address newGuardian) external onlyGovernance {
        if (newGovernance == address(0) || newGuardian == address(0)) revert ZeroAddress();
        pendingGovernance = newGovernance;
        pendingGuardian = newGuardian;
        rolesReadyAt = block.timestamp + TIMELOCK_DELAY;
        emit RolesQueued(newGovernance, newGuardian, rolesReadyAt);
    }

    function cancelRoles() external onlyGovernance {
        if (rolesReadyAt == 0) revert NotQueued();
        _clearRoles();
        emit RolesCancelled();
    }

    function applyRoles() external {
        if (rolesReadyAt == 0) revert NotQueued();
        if (block.timestamp < rolesReadyAt) revert TimelockActive();
        governance = pendingGovernance;
        guardian = pendingGuardian;
        _clearRoles();
        emit RolesChanged(governance, guardian);
    }

    function _clearRoles() internal {
        pendingGovernance = address(0);
        pendingGuardian = address(0);
        rolesReadyAt = 0;
    }

    function _queue(bytes32 id, bytes32 kind) internal returns (uint256 t) {
        t = block.timestamp + TIMELOCK_DELAY;
        readyAt[id] = t;
        emit OpQueued(id, kind, t);
    }

    function _consume(bytes32 id) internal {
        uint256 t = readyAt[id];
        if (t == 0) revert NotQueued();
        if (block.timestamp < t) revert TimelockActive();
        delete readyAt[id];
    }

    // Op ids embed restrictionEpoch: after a pause, ids queued before it no longer resolve.

    function policyOpId(bytes32 newRoot) public view returns (bytes32) {
        return keccak256(abi.encode(OP_POLICY, restrictionEpoch, newRoot));
    }

    function budgetOpId(address agent, address asset, uint256 amount) public view returns (bytes32) {
        return keccak256(abi.encode(OP_BUDGET, restrictionEpoch, budgetGeneration[agent][asset], agent, asset, amount));
    }

    function unpauseOpId() public view returns (bytes32) {
        return keccak256(abi.encode(OP_UNPAUSE, restrictionEpoch));
    }

    function unpauseAgentOpId(address agent) public view returns (bytes32) {
        return keccak256(abi.encode(OP_UNPAUSE_AGENT, restrictionEpoch, agent));
    }

    function recoveryOpId(address newRecovery) public view returns (bytes32) {
        return keccak256(abi.encode(OP_RECOVERY, restrictionEpoch, newRecovery));
    }

    /// @dev Binds the current recovery address, so changing it cancels queued sweeps.
    function sweepOpId(address asset, uint256 amount) public view returns (bytes32) {
        return keccak256(abi.encode(OP_SWEEP, restrictionEpoch, recovery, asset, amount));
    }

    // =============================================================
    // BUDGET ACCOUNTING
    // =============================================================

    function _bucket() internal view returns (uint256) {
        return block.timestamp / BUCKET;
    }

    /// @dev Spend in buckets [b - WINDOW_BUCKETS, b]. Every instant in the 24 hours before now
    ///      falls in one of them, so the sum bounds spend over any 24-hour period.
    function _spentInWindow(address agent, address asset) internal view returns (uint256 sum) {
        uint256 b = _bucket();
        uint256 first = b > WINDOW_BUCKETS ? b - WINDOW_BUCKETS : 0;
        mapping(uint256 => uint256) storage s = spentInBucket[agent][asset];
        for (uint256 i = first; i <= b; i++) {
            sum += s[i];
        }
    }

    function _spend(address agent, address asset, uint256 amount) internal {
        if (amount == 0) return;
        if (_spentInWindow(agent, asset) + amount > budget[agent][asset]) revert BudgetExceeded();
        spentInBucket[agent][asset][_bucket()] += amount;
    }

    // =============================================================
    // POLICY LEAVES
    // =============================================================

    /// @notice Leaf hash, compatible with OpenZeppelin StandardMerkleTree over
    ///         ["bytes32","address","address","uint256","bytes4","bytes32"].
    function policyLeaf(address target, address asset, uint256 maxAmount, bytes4 selector, bytes32 calldataHash)
        public
        pure
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(keccak256(abi.encode(_POLICY_LEAF_DOMAIN, target, asset, maxAmount, selector, calldataHash)))
        );
    }

    function _selector(bytes calldata data) internal pure returns (bytes4) {
        if (data.length == 0) return bytes4(0);
        if (data.length < 4) revert MalformedCalldata();
        bytes4 sel = bytes4(data[:4]);
        // bytes4(0) is reserved for empty calldata, so a selector-0 leaf can only authorise a plain transfer.
        if (sel == bytes4(0)) revert MalformedCalldata();
        return sel;
    }

    function _checkPolicy(
        BoundedPayload calldata payload,
        bytes calldata callData,
        PolicyRule calldata rule,
        bytes32[] calldata policyProof
    ) internal view {
        bytes32 dataHash = keccak256(callData);
        if (dataHash != payload.calldataHash) revert InvalidPayload();
        bytes32 leaf = policyLeaf(payload.target, payload.asset, rule.maxAmount, _selector(callData), rule.calldataHash);
        if (!MerkleProof.verify(policyProof, policyRoot, leaf)) revert InvalidPolicyProof();
        if (leafRevoked[policyEpoch][leaf]) revert LeafRevoked();
        if (payload.amount > rule.maxAmount) revert AmountAboveLimit();
        if (rule.calldataHash != bytes32(0) && rule.calldataHash != dataHash) revert CalldataMismatch();
    }

    function _intentDigest(BoundedIntent calldata intent) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                _BOUNDED_INTENT_TYPEHASH,
                intent.payloadHash,
                intent.expiry,
                intent.nonce,
                intent.agentId,
                intent.policyEpoch
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _DOMAIN_SEPARATOR, structHash));
    }

    // =============================================================
    // EXECUTION
    // =============================================================

    function execute(
        BoundedIntent calldata intent,
        BoundedPayload calldata payload,
        bytes calldata callData,
        bytes calldata signature,
        PolicyRule calldata rule,
        bytes32[] calldata policyProof
    ) external payable nonReentrant {
        if (msg.sender != payload.caller) revert WrongCaller();
        if (paused) revert ExecutionPaused();
        if (agentPaused[intent.agentId]) revert AgentIsPaused();

        // Temporal + nonce
        if (block.timestamp >= intent.expiry) revert IntentExpired();
        if (intent.nonce != agentNonces[intent.agentId] + 1) revert InvalidNonce();

        // Policy binding
        if (intent.policyEpoch != policyEpoch) revert PolicyMismatch();
        if (payload.policyRoot != policyRoot) revert PolicyRootMismatch();

        // Payload binding, policy membership and per-call limits
        if (keccak256(abi.encode(payload)) != intent.payloadHash) revert InvalidPayload();
        _checkPolicy(payload, callData, rule, policyProof);

        // Signature
        bytes32 digest = _intentDigest(intent);
        if (digest.recover(signature) != intent.agentId) revert InvalidSignature();

        // Effects before interactions: consume the nonce and budget first.
        agentNonces[intent.agentId] = intent.nonce;
        _spend(intent.agentId, payload.asset, payload.amount);

        // Transfer + Execute
        if (payload.asset != address(0) && payload.amount > 0) {
            IERC20(payload.asset).safeTransfer(payload.target, payload.amount);
        }

        uint256 ethValue = payload.asset == address(0) ? payload.amount : 0;
        (bool ok,) = payload.target.call{value: ethValue}(callData);
        if (!ok) revert CallFailed();

        emit IntentExecuted(intent.agentId, digest, payload.target, payload.asset, payload.amount);
    }

    // =============================================================
    // VIEW FUNCTIONS
    // =============================================================

    function domainSeparator() external view returns (bytes32) {
        return _DOMAIN_SEPARATOR;
    }

    function getPolicyLeafDomain() external pure returns (bytes32) {
        return _POLICY_LEAF_DOMAIN;
    }

    function getAgentState(address agent, address asset)
        external
        view
        returns (uint64 nonce, uint256 agentBudget, uint256 spentInWindow)
    {
        nonce = agentNonces[agent];
        agentBudget = budget[agent][asset];
        spentInWindow = _spentInWindow(agent, asset);
    }

    receive() external payable {}
}
