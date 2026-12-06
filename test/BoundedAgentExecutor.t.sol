// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {BoundedAgentExecutor} from "../src/BoundedAgentExecutor.sol";

contract TestToken is ERC20 {
    constructor() ERC20("Test USD", "TUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev A target that tries to re-enter execute with the intent it is being paid through.
contract ReentrantTarget {
    BoundedAgentExecutor public executor;
    bytes public replay;
    bool public reentryFailed;

    function arm(BoundedAgentExecutor e, bytes calldata call) external {
        executor = e;
        replay = call;
    }

    function hit() external {
        (bool ok,) = address(executor).call(replay);
        reentryFailed = !ok;
    }
}

contract BoundedAgentExecutorTest is Test {
    BoundedAgentExecutor ex;
    TestToken usdc;

    address governance = makeAddr("governance");
    address guardian = makeAddr("guardian");
    address merchant = makeAddr("merchant");
    address vault = makeAddr("vault"); // recovery address
    address agent;
    uint256 agentKey;

    uint256 constant BUDGET = 1_000e6;
    uint256 constant CAP = 600e6; // per-call cap of the main leaf
    bytes32 constant EMPTY_HASH = keccak256("");

    bytes32 leafUsdc; // (merchant, usdc, CAP, empty calldata, pinned)
    bytes32 leafEth; // (merchant, ETH, 1 ether, empty calldata, pinned)
    bytes32 root;

    function setUp() public {
        vm.warp(1_700_000_000);
        (agent, agentKey) = makeAddrAndKey("agent");
        usdc = new TestToken();

        leafUsdc = _leaf(merchant, address(usdc), CAP, bytes4(0), EMPTY_HASH);
        leafEth = _leaf(merchant, address(0), 1 ether, bytes4(0), EMPTY_HASH);
        root = _pair(leafUsdc, leafEth);

        BoundedAgentExecutor.InitialBudget[] memory b = new BoundedAgentExecutor.InitialBudget[](2);
        b[0] = BoundedAgentExecutor.InitialBudget(agent, address(usdc), BUDGET);
        b[1] = BoundedAgentExecutor.InitialBudget(agent, address(0), 1 ether);
        ex = new BoundedAgentExecutor(governance, guardian, vault, root, b);

        usdc.mint(address(ex), 100_000e6);
        vm.deal(address(ex), 100 ether);
    }

    // ------------------------------------------------------------------ helpers

    function _leaf(address target, address asset, uint256 maxAmount, bytes4 sel, bytes32 dataHash)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(keccak256(abi.encode(keccak256("POLICY_LEAF_V2"), target, asset, maxAmount, sel, dataHash)))
        );
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _proof(bytes32 sibling) internal pure returns (bytes32[] memory p) {
        p = new bytes32[](1);
        p[0] = sibling;
    }

    struct Call {
        BoundedAgentExecutor.BoundedIntent intent;
        BoundedAgentExecutor.BoundedPayload payload;
        bytes data;
        bytes sig;
        BoundedAgentExecutor.PolicyRule rule;
        bytes32[] proof;
    }

    function _build(
        address target,
        address asset,
        uint256 amount,
        bytes memory data,
        uint256 maxAmount,
        bytes32 pin,
        bytes32[] memory proof
    ) internal view returns (Call memory c) {
        c.payload = BoundedAgentExecutor.BoundedPayload(
            ex.policyRoot(), target, asset, amount, keccak256(data), address(this), bytes32(0)
        );
        c.intent = BoundedAgentExecutor.BoundedIntent(
            keccak256(abi.encode(c.payload)),
            uint64(block.timestamp + 3 days), // outlives a policy swap
            ex.agentNonces(agent) + 1,
            agent,
            ex.policyEpoch()
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "BoundedIntent(bytes32 payloadHash,uint64 expiry,uint64 nonce,address agentId,uint256 policyEpoch)"
                ),
                c.intent.payloadHash,
                c.intent.expiry,
                c.intent.nonce,
                c.intent.agentId,
                c.intent.policyEpoch
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(agentKey, keccak256(abi.encodePacked("\x19\x01", ex.domainSeparator(), structHash)));
        c.sig = abi.encodePacked(r, s, v);
        c.data = data;
        c.rule = BoundedAgentExecutor.PolicyRule(maxAmount, pin);
        c.proof = proof;
    }

    function _usdc(uint256 amount) internal view returns (Call memory) {
        return _build(merchant, address(usdc), amount, "", CAP, EMPTY_HASH, _proof(leafEth));
    }

    function _run(Call memory c) internal {
        ex.execute(c.intent, c.payload, c.data, c.sig, c.rule, c.proof);
    }

    function _expectRevert(Call memory c, bytes4 err) internal {
        vm.expectRevert(err);
        ex.execute(c.intent, c.payload, c.data, c.sig, c.rule, c.proof);
    }

    // ------------------------------------------------------------------ execution and per-call limits

    function test_execute_transfers_and_records() public {
        _run(_usdc(100e6));
        assertEq(usdc.balanceOf(merchant), 100e6);
        (uint64 nonce,, uint256 spent) = ex.getAgentState(agent, address(usdc));
        assertEq(nonce, 1);
        assertEq(spent, 100e6);
    }

    function test_amount_is_a_cap_not_an_exact_match() public {
        _run(_usdc(1)); // anything up to CAP uses the same leaf
        _expectRevert(_usdc(CAP + 1), BoundedAgentExecutor.AmountAboveLimit.selector);
    }

    function test_calldata_selector_must_match_leaf() public {
        // The leaves only allow empty calldata, so a token call to the merchant is out of policy.
        bytes memory data = abi.encodeWithSignature("transfer(address,uint256)", agent, 1);
        Call memory c = _build(merchant, address(usdc), 1, data, CAP, EMPTY_HASH, _proof(leafEth));
        _expectRevert(c, BoundedAgentExecutor.InvalidPolicyProof.selector);
    }

    function test_pinned_calldata_is_enforced() public {
        bytes memory allowed = abi.encodeWithSignature("ping(uint256)", 1);
        bytes memory other = abi.encodeWithSignature("ping(uint256)", 2);
        bytes32 l = _leaf(merchant, address(0), 0, bytes4(keccak256("ping(uint256)")), keccak256(allowed));
        _swapRoot(_pair(l, leafUsdc));

        Call memory c = _build(merchant, address(0), 0, other, 0, keccak256(allowed), _proof(leafUsdc));
        _expectRevert(c, BoundedAgentExecutor.CalldataMismatch.selector);
    }

    function test_malformed_and_zero_selector_calldata_rejected() public {
        _expectRevert(
            _build(merchant, address(usdc), 1, hex"aabbcc", CAP, EMPTY_HASH, _proof(leafEth)),
            BoundedAgentExecutor.MalformedCalldata.selector
        );
        // A 0x00000000 selector would otherwise match the empty-calldata (plain transfer) leaves.
        _expectRevert(
            _build(merchant, address(usdc), 1, hex"00000000ff", CAP, bytes32(0), _proof(leafEth)),
            BoundedAgentExecutor.MalformedCalldata.selector
        );
    }

    // ------------------------------------------------------------------ budget: per asset, any 24 hours

    function test_budget_is_per_asset() public {
        _run(_usdc(CAP));
        // ETH spend counts against the ETH budget only, in wei.
        _run(_build(merchant, address(0), 1 ether, "", 1 ether, EMPTY_HASH, _proof(leafUsdc)));
        assertEq(merchant.balance, 1 ether);
        _run(_usdc(BUDGET - CAP)); // USDC budget unaffected by the ETH spend
    }

    function test_no_double_spend_across_midnight() public {
        // Last minute of a UTC day.
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 60);
        _run(_usdc(CAP));
        _run(_usdc(BUDGET - CAP));
        // Two minutes later it is a new calendar day; the old contract allowed a full new budget here.
        vm.warp(block.timestamp + 120);
        _expectRevert(_usdc(1), BoundedAgentExecutor.BudgetExceeded.selector);
    }

    function test_window_never_exceeds_budget_in_24h_and_then_frees() public {
        vm.warp((block.timestamp / 1 hours + 1) * 1 hours - 1); // last second of an hour bucket
        uint256 t0 = block.timestamp;
        _run(_usdc(CAP));
        _run(_usdc(BUDGET - CAP));

        vm.warp(t0 + 24 hours); // exactly 24 h later: still inside the window
        _expectRevert(_usdc(1), BoundedAgentExecutor.BudgetExceeded.selector);

        vm.warp(t0 + 24 hours + 1); // the spend's bucket has left the window
        _run(_usdc(CAP));
    }

    // ------------------------------------------------------------------ asymmetric governance

    function test_budget_raise_is_timelocked() public {
        vm.prank(governance);
        ex.queueBudget(agent, address(usdc), 5 * BUDGET);
        vm.expectRevert(BoundedAgentExecutor.TimelockActive.selector);
        ex.applyBudget(agent, address(usdc), 5 * BUDGET);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.applyBudget(agent, address(usdc), 5 * BUDGET);
        assertEq(ex.budget(agent, address(usdc)), 5 * BUDGET);
    }

    function test_guardian_lowers_budget_immediately_and_kills_queued_raise() public {
        vm.prank(governance);
        ex.queueBudget(agent, address(usdc), 5 * BUDGET);

        vm.prank(guardian);
        ex.lowerBudget(agent, address(usdc), 0);
        _expectRevert(_usdc(1), BoundedAgentExecutor.BudgetExceeded.selector);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.applyBudget(agent, address(usdc), 5 * BUDGET);
    }

    function test_lower_budget_cannot_raise() public {
        vm.prank(guardian);
        vm.expectRevert(BoundedAgentExecutor.NotALowering.selector);
        ex.lowerBudget(agent, address(usdc), BUDGET + 1);
    }

    function test_guardian_cannot_loosen() public {
        vm.startPrank(guardian);
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queueBudget(agent, address(usdc), 1);
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queuePolicyUpdate(bytes32(uint256(1)));
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queueRoles(guardian, guardian);
        vm.stopPrank();
    }

    function test_strangers_cannot_restrict() public {
        vm.expectRevert(BoundedAgentExecutor.NotGovernanceOrGuardian.selector);
        ex.pause();
    }

    function test_pause_is_immediate_unpause_is_timelocked() public {
        vm.prank(guardian);
        ex.pause();
        _expectRevert(_usdc(1), BoundedAgentExecutor.ExecutionPaused.selector);

        vm.prank(guardian);
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queueUnpause();

        vm.prank(governance);
        ex.queueUnpause();
        vm.expectRevert(BoundedAgentExecutor.TimelockActive.selector);
        ex.unpause();

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.unpause();
        _run(_usdc(1));
    }

    function test_pause_agent_only_stops_that_agent() public {
        vm.prank(guardian);
        ex.pauseAgent(agent);
        _expectRevert(_usdc(1), BoundedAgentExecutor.AgentIsPaused.selector);
        assertFalse(ex.paused());
    }

    function test_pause_cancels_everything_queued() public {
        bytes32 newRoot = keccak256("new root");
        vm.startPrank(governance);
        ex.queuePolicyUpdate(newRoot);
        ex.queueBudget(agent, address(usdc), 5 * BUDGET);
        vm.stopPrank();

        vm.prank(guardian);
        ex.pauseAgent(makeAddr("someone else"));

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.activatePolicy(newRoot);
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.applyBudget(agent, address(usdc), 5 * BUDGET);
    }

    function test_unpause_queued_before_a_new_pause_dies() public {
        vm.prank(guardian);
        ex.pause();
        vm.prank(governance);
        ex.queueUnpause();
        vm.prank(guardian);
        ex.pause(); // second incident

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.unpause();
    }

    function test_guardian_cancels_queued_policy() public {
        bytes32 newRoot = keccak256("new root");
        vm.prank(governance);
        bytes32 id = ex.queuePolicyUpdate(newRoot);
        vm.prank(guardian);
        ex.cancel(id);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.activatePolicy(newRoot);
    }

    function test_revoke_leaf_is_immediate_and_reset_by_new_policy() public {
        vm.prank(guardian);
        ex.revokeLeaf(leafUsdc);
        _expectRevert(_usdc(1), BoundedAgentExecutor.LeafRevoked.selector);

        // Re-issuing the same root goes through the timelock and starts a clean epoch.
        _swapRoot(root);
        _run(_usdc(1));
    }

    function test_policy_activation_invalidates_old_intents() public {
        Call memory c = _usdc(1);
        _swapRoot(root);
        _expectRevert(c, BoundedAgentExecutor.PolicyMismatch.selector);
    }

    // ------------------------------------------------------------------ roles

    function test_roles_rotate_through_timelock() public {
        address newGov = makeAddr("newGov");
        address newGuard = makeAddr("newGuard");
        vm.prank(governance);
        ex.queueRoles(newGov, newGuard);

        vm.expectRevert(BoundedAgentExecutor.TimelockActive.selector);
        ex.applyRoles();

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.applyRoles();
        assertEq(ex.governance(), newGov);
        assertEq(ex.guardian(), newGuard);
    }

    function test_guardian_cannot_block_its_own_replacement() public {
        vm.prank(governance);
        ex.queueRoles(governance, makeAddr("newGuard"));

        vm.startPrank(guardian);
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.cancelRoles();
        ex.pause(); // a pause cancels loosening ops, but not a role change
        vm.stopPrank();

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.applyRoles();
        assertEq(ex.guardian(), makeAddr("newGuard"));
    }

    // ------------------------------------------------------------------ recovery and sweep

    function test_sweep_needs_global_pause() public {
        vm.prank(governance);
        vm.expectRevert(BoundedAgentExecutor.NotPaused.selector);
        ex.queueSweep(address(usdc), 1);

        vm.prank(guardian);
        ex.pauseAgent(agent); // a per-agent pause is not enough
        vm.prank(governance);
        vm.expectRevert(BoundedAgentExecutor.NotPaused.selector);
        ex.queueSweep(address(usdc), 1);
    }

    function test_sweep_pays_recovery_after_timelock_and_ignores_budgets() public {
        vm.prank(guardian);
        ex.pause();
        vm.startPrank(governance);
        ex.queueSweep(address(usdc), 100_000e6); // far above the agent budget
        ex.queueSweep(address(0), 100 ether);
        vm.stopPrank();

        vm.expectRevert(BoundedAgentExecutor.TimelockActive.selector);
        ex.sweep(address(usdc), 100_000e6);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.prank(makeAddr("anyone"));
        ex.sweep(address(usdc), 100_000e6);
        ex.sweep(address(0), 100 ether);
        assertEq(usdc.balanceOf(vault), 100_000e6);
        assertEq(vault.balance, 100 ether);
        assertEq(usdc.balanceOf(address(ex)), 0);
        assertEq(usdc.balanceOf(governance), 0);

        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector); // consumed
        ex.sweep(address(usdc), 100_000e6);
    }

    function test_guardian_cannot_queue_sweep_but_can_cancel_it() public {
        vm.startPrank(guardian);
        ex.pause();
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queueSweep(address(usdc), 1);
        vm.stopPrank();

        vm.prank(governance);
        bytes32 id = ex.queueSweep(address(usdc), 1);
        vm.prank(guardian);
        ex.cancel(id);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.sweep(address(usdc), 1);
    }

    function test_new_pause_cancels_queued_sweep() public {
        vm.prank(guardian);
        ex.pause();
        vm.prank(governance);
        ex.queueSweep(address(usdc), 1);
        vm.prank(guardian);
        ex.pauseAgent(agent);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.sweep(address(usdc), 1);
    }

    function test_sweep_dies_once_unpaused() public {
        vm.prank(guardian);
        ex.pause();
        vm.startPrank(governance);
        ex.queueSweep(address(usdc), 1);
        ex.queueUnpause();
        vm.stopPrank();

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.unpause();
        vm.expectRevert(BoundedAgentExecutor.NotPaused.selector);
        ex.sweep(address(usdc), 1);
    }

    function test_recovery_change_is_timelocked() public {
        address newVault = makeAddr("newVault");
        vm.prank(guardian);
        vm.expectRevert(BoundedAgentExecutor.NotGovernance.selector);
        ex.queueRecovery(newVault);

        vm.prank(governance);
        ex.queueRecovery(newVault);
        vm.expectRevert(BoundedAgentExecutor.TimelockActive.selector);
        ex.applyRecovery(newVault);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.applyRecovery(newVault);
        assertEq(ex.recovery(), newVault);
    }

    function test_guardian_cancels_recovery_change() public {
        vm.prank(governance);
        bytes32 id = ex.queueRecovery(governance);
        vm.prank(guardian);
        ex.cancel(id);

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.applyRecovery(governance);
        assertEq(ex.recovery(), vault);
    }

    /// A sweep queued for the old recovery address cannot pay the new one.
    function test_recovery_change_cancels_queued_sweep() public {
        vm.prank(guardian);
        ex.pause();
        vm.startPrank(governance);
        ex.queueSweep(address(usdc), 1);
        ex.queueRecovery(governance);
        vm.stopPrank();

        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.applyRecovery(governance);
        vm.expectRevert(BoundedAgentExecutor.NotQueued.selector);
        ex.sweep(address(usdc), 1);
        assertEq(usdc.balanceOf(governance), 0);
    }

    function test_recovery_cannot_be_zero() public {
        vm.prank(governance);
        vm.expectRevert(BoundedAgentExecutor.ZeroAddress.selector);
        ex.queueRecovery(address(0));

        vm.expectRevert(BoundedAgentExecutor.ZeroAddress.selector);
        new BoundedAgentExecutor(governance, guardian, address(0), root, new BoundedAgentExecutor.InitialBudget[](0));
    }

    function test_constructor_rejects_zero_roles() public {
        vm.expectRevert(BoundedAgentExecutor.ZeroAddress.selector);
        new BoundedAgentExecutor(address(0), guardian, vault, root, new BoundedAgentExecutor.InitialBudget[](0));
    }

    // ------------------------------------------------------------------ caller binding

    function test_only_the_signed_caller_can_submit() public {
        Call memory c = _usdc(100e6); // payload.caller = this test contract
        vm.prank(makeAddr("frontrunner"));
        vm.expectRevert(BoundedAgentExecutor.WrongCaller.selector);
        ex.execute(c.intent, c.payload, c.data, c.sig, c.rule, c.proof);
        _run(c); // the named caller still can
    }

    function test_caller_and_context_are_signed() public {
        Call memory c = _usdc(100e6);
        address frontrunner = makeAddr("frontrunner");
        c.payload.caller = frontrunner; // no longer matches the signed payloadHash
        vm.prank(frontrunner);
        vm.expectRevert(BoundedAgentExecutor.InvalidPayload.selector);
        ex.execute(c.intent, c.payload, c.data, c.sig, c.rule, c.proof);

        c = _usdc(100e6);
        c.payload.context = keccak256("something else");
        _expectRevert(c, BoundedAgentExecutor.InvalidPayload.selector);
    }

    // ------------------------------------------------------------------ reentrancy

    function test_target_cannot_replay_intent_by_reentering() public {
        ReentrantTarget t = new ReentrantTarget();
        bytes memory data = abi.encodeCall(ReentrantTarget.hit, ());
        bytes32 l = _leaf(address(t), address(usdc), CAP, ReentrantTarget.hit.selector, keccak256(data));
        _swapRoot(_pair(l, leafUsdc));

        Call memory c = _build(address(t), address(usdc), 100e6, data, CAP, keccak256(data), _proof(leafUsdc));
        t.arm(ex, abi.encodeCall(BoundedAgentExecutor.execute, (c.intent, c.payload, c.data, c.sig, c.rule, c.proof)));
        _run(c);

        assertTrue(t.reentryFailed());
        assertEq(usdc.balanceOf(address(t)), 100e6); // paid once, not twice
        (uint64 nonce,,) = ex.getAgentState(agent, address(usdc));
        assertEq(nonce, 1);
    }

    // ------------------------------------------------------------------ leaf format

    function test_policy_leaf_matches_standard_merkle_tree_encoding() public view {
        assertEq(ex.policyLeaf(merchant, address(usdc), CAP, bytes4(0), EMPTY_HASH), leafUsdc);
        assertEq(ex.getPolicyLeafDomain(), keccak256("POLICY_LEAF_V2"));
    }

    // ------------------------------------------------------------------ internal

    function _swapRoot(bytes32 newRoot) internal {
        vm.prank(governance);
        ex.queuePolicyUpdate(newRoot);
        vm.warp(block.timestamp + ex.TIMELOCK_DELAY());
        ex.activatePolicy(newRoot);
    }
}
