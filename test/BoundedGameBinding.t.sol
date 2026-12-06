// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {BoundedAgentExecutor} from "../src/BoundedAgentExecutor.sol";
import {BoundedVoxelVerse} from "../src/BoundedVoxelVerse.sol";
import {BoundedVoxelVerseCoordination} from "../src/BoundedVoxelVerseCoordination.sol";
import {IAgentCoordination} from "../src/IAgentCoordination.sol";
import {BoundedCoordination} from "../src/BoundedCoordination.sol";

contract GameToken is ERC20 {
    constructor() ERC20("Test USD", "TUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev An agent intent signed for one game contract and one item cannot be spent elsewhere,
///      nor redirected to another item or buyer through that game.
contract BoundedGameBindingTest is Test {
    BoundedAgentExecutor ex;
    BoundedVoxelVerse game;
    BoundedVoxelVerseCoordination coordGame;
    GameToken usdc;

    BoundedCoordination coordination; // the game's own ERC-8001 contract
    address npc;
    uint256 npcKey;
    address frontrunner = makeAddr("frontrunner");
    address agent;
    uint256 agentKey;

    bytes32 constant SWORD = keccak256("sword");
    bytes32 constant CROWN = keccak256("crown");
    uint256 constant PRICE = 50e6;
    bytes32 constant EMPTY_HASH = keccak256("");
    bytes32 leaf;

    struct Signed {
        BoundedAgentExecutor.BoundedIntent intent;
        BoundedAgentExecutor.BoundedPayload payload;
        bytes sig;
    }

    function setUp() public {
        vm.warp(1_700_000_000);
        (agent, agentKey) = makeAddrAndKey("agent");
        (npc, npcKey) = makeAddrAndKey("npc");
        usdc = new GameToken();

        // One-leaf tree: the root is the leaf and the proof is empty.
        leaf = keccak256(
            bytes.concat(
                keccak256(abi.encode(keccak256("POLICY_LEAF_V2"), npc, address(usdc), 100e6, bytes4(0), EMPTY_HASH))
            )
        );
        BoundedAgentExecutor.InitialBudget[] memory b = new BoundedAgentExecutor.InitialBudget[](1);
        b[0] = BoundedAgentExecutor.InitialBudget(agent, address(usdc), 1_000e6);
        ex = new BoundedAgentExecutor(makeAddr("gov"), makeAddr("guard"), makeAddr("vault"), leaf, b);
        usdc.mint(address(ex), 10_000e6);

        game = new BoundedVoxelVerse(address(usdc), address(ex));
        game.registerNPC(npc, "Smith");
        coordGame = new BoundedVoxelVerseCoordination(address(ex), address(usdc));
        coordination = BoundedCoordination(address(coordGame.coordination()));
        coordGame.registerNPC(npc, "Smith");
    }

    function _sign(address caller, bytes32 context) internal view returns (Signed memory s) {
        s.payload = BoundedAgentExecutor.BoundedPayload(
            ex.policyRoot(), npc, address(usdc), PRICE, EMPTY_HASH, caller, context
        );
        s.intent = BoundedAgentExecutor.BoundedIntent(
            keccak256(abi.encode(s.payload)), uint64(block.timestamp + 1 hours), 1, agent, ex.policyEpoch()
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "BoundedIntent(bytes32 payloadHash,uint64 expiry,uint64 nonce,address agentId,uint256 policyEpoch)"
                ),
                s.intent.payloadHash,
                s.intent.expiry,
                s.intent.nonce,
                s.intent.agentId,
                s.intent.policyEpoch
            )
        );
        (uint8 v, bytes32 r, bytes32 sg) =
            vm.sign(agentKey, keccak256(abi.encodePacked("\x19\x01", ex.domainSeparator(), structHash)));
        s.sig = abi.encodePacked(r, sg, v);
    }

    function _rule() internal pure returns (BoundedAgentExecutor.PolicyRule memory) {
        return BoundedAgentExecutor.PolicyRule(100e6, EMPTY_HASH);
    }

    // ------------------------------------------------------------------ BoundedVoxelVerse

    function test_game_purchase_credits_the_signed_item() public {
        Signed memory s = _sign(address(game), game.purchaseContext(SWORD));
        vm.prank(frontrunner); // anyone may relay it; only the signed outcome can happen
        game.boundedPurchase(s.intent, s.payload, "", s.sig, _rule(), new bytes32[](0), SWORD);
        assertEq(game.inventory(agent, SWORD), 1);
        assertEq(usdc.balanceOf(npc), PRICE);
    }

    function test_intent_for_game_cannot_be_spent_directly() public {
        Signed memory s = _sign(address(game), game.purchaseContext(SWORD));
        vm.prank(frontrunner);
        vm.expectRevert(BoundedAgentExecutor.WrongCaller.selector);
        ex.execute(s.intent, s.payload, "", s.sig, _rule(), new bytes32[](0));
        assertEq(usdc.balanceOf(npc), 0);
    }

    function test_game_rejects_a_different_item() public {
        Signed memory s = _sign(address(game), game.purchaseContext(SWORD));
        vm.prank(frontrunner);
        vm.expectRevert(BoundedVoxelVerse.ContextMismatch.selector);
        game.boundedPurchase(s.intent, s.payload, "", s.sig, _rule(), new bytes32[](0), CROWN);
    }

    function test_intent_for_one_game_cannot_run_through_another() public {
        // Even with a context the other game accepts, the executor only takes it from `game`.
        Signed memory s = _sign(address(game), coordGame.purchaseContext(SWORD));
        vm.expectRevert(BoundedAgentExecutor.WrongCaller.selector);
        coordGame.boundedPurchase(s.intent, s.payload, s.sig, _rule(), new bytes32[](0), SWORD);
    }

    // ------------------------------------------------------------------ BoundedVoxelVerseCoordination

    bytes32 constant PURCHASE = keccak256("PURCHASE_COORD_V1");
    bytes32 constant TRADE = keccak256("TRADE_COORD_V1");

    /// @dev The agent proposes and the NPC accepts, so the coordination is Ready.
    function _agree(bytes32 coordType, bytes memory data, uint64 nonce)
        internal
        returns (bytes32, IAgentCoordination.CoordinationPayload memory)
    {
        return _agree(coordType, data, nonce, 1 hours);
    }

    function _agree(bytes32 coordType, bytes memory data, uint64 nonce, uint256 acceptFor)
        internal
        returns (bytes32 intentHash, IAgentCoordination.CoordinationPayload memory payload)
    {
        payload = IAgentCoordination.CoordinationPayload(
            keccak256("V1"), coordType, data, bytes32(0), block.timestamp, ""
        );
        address[] memory participants = new address[](2);
        (participants[0], participants[1]) = agent < npc ? (agent, npc) : (npc, agent);
        IAgentCoordination.AgentIntent memory intent = IAgentCoordination.AgentIntent(
            coordination.hashPayload(payload),
            uint64(block.timestamp + 1 hours),
            nonce,
            agent,
            coordType,
            PRICE,
            participants
        );
        (uint8 v, bytes32 r, bytes32 sg) = vm.sign(agentKey, coordination.getIntentDigest(intent));
        intentHash = coordination.proposeCoordination(intent, abi.encodePacked(r, sg, v), payload);

        IAgentCoordination.AcceptanceAttestation memory att = IAgentCoordination.AcceptanceAttestation(
            intentHash, npc, 0, uint64(block.timestamp + acceptFor), bytes32(0), ""
        );
        (v, r, sg) = vm.sign(npcKey, coordination.getAcceptanceDigest(att));
        att.signature = abi.encodePacked(r, sg, v);
        coordination.acceptCoordination(intentHash, att);
        (IAgentCoordination.Status status,,,,) = coordination.getCoordinationStatus(intentHash);
        assertEq(uint8(status), uint8(IAgentCoordination.Status.Ready));
    }

    function _executeAs(
        address who,
        bytes32 intentHash,
        Signed memory s,
        IAgentCoordination.CoordinationPayload memory payload
    ) internal {
        vm.prank(who);
        coordGame.executeBoundedCoordination(intentHash, s.intent, s.payload, s.sig, _rule(), new bytes32[](0), payload);
    }

    function test_coordination_executes_the_agreed_purchase() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        _executeAs(npc, h, s, p);
        assertEq(coordGame.inventory(agent, SWORD), 1);
        assertEq(usdc.balanceOf(npc), PRICE);
    }

    function test_participant_cannot_substitute_purchase_data() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));

        p.coordinationData = abi.encode(agent, npc, CROWN, PRICE); // a different item: only the payload check stops this
        vm.expectRevert(BoundedVoxelVerseCoordination.PayloadMismatch.selector);
        _executeAs(npc, h, s, p);

        p.coordinationData = abi.encode(npc, npc, SWORD, PRICE); // credit the NPC instead
        vm.expectRevert(BoundedVoxelVerseCoordination.PayloadMismatch.selector);
        _executeAs(npc, h, s, p);
    }

    function test_bounded_intent_cannot_be_paired_with_another_coordination() public {
        (bytes32 sword,) = _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1);
        (bytes32 crown, IAgentCoordination.CoordinationPayload memory pc) =
            _agree(PURCHASE, abi.encode(agent, npc, CROWN, PRICE), 2);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(sword));

        vm.expectRevert(BoundedVoxelVerseCoordination.ContextMismatch.selector);
        _executeAs(npc, crown, s, pc);
    }

    function test_only_purchase_coordinations_are_paid() public {
        // A trade's data has the same shape, so it would otherwise decode as a purchase.
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(TRADE, abi.encode(agent, npc, SWORD, bytes32(PRICE)), 1);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        vm.expectRevert(BoundedVoxelVerseCoordination.InvalidCoordinationType.selector);
        _executeAs(npc, h, s, p);
    }

    function test_agent_only_pays_for_its_own_purchase() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(npc, npc, SWORD, PRICE), 1);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        vm.expectRevert(BoundedVoxelVerseCoordination.AgentNotBuyer.selector);
        _executeAs(npc, h, s, p);
    }

    // ------------------------------------------------------------------ single execution

    function test_coordination_is_executed_once() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        _executeAs(npc, h, s, p);

        (IAgentCoordination.Status status,,,,) = coordination.getCoordinationStatus(h);
        assertEq(uint8(status), uint8(IAgentCoordination.Status.Executed));

        // Neither the ERC-8001 contract nor the game will run it again.
        vm.expectRevert(IAgentCoordination.ERC8001_NotReady.selector);
        coordination.executeCoordination(h, p, "");
        vm.expectRevert(BoundedVoxelVerseCoordination.AlreadyExecuted.selector);
        _executeAs(npc, h, s, p);
        assertEq(usdc.balanceOf(npc), PRICE); // paid once
    }

    function test_only_the_game_can_execute_its_coordinations() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1);
        vm.prank(frontrunner);
        vm.expectRevert(BoundedCoordination.NotGame.selector);
        coordination.executeCoordination(h, p, "");

        // Still Ready, so the purchase goes through.
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        _executeAs(npc, h, s, p);
        assertEq(coordGame.inventory(agent, SWORD), 1);
    }

    function test_expired_acceptance_blocks_execution() public {
        (bytes32 h, IAgentCoordination.CoordinationPayload memory p) =
            _agree(PURCHASE, abi.encode(agent, npc, SWORD, PRICE), 1, 10 minutes);
        Signed memory s = _sign(address(coordGame), coordGame.coordinationContext(h));
        vm.warp(block.timestamp + 10 minutes);
        vm.expectRevert(abi.encodeWithSelector(IAgentCoordination.ERC8001_ExpiredAcceptance.selector, npc));
        _executeAs(npc, h, s, p);
    }

    function test_coordination_simple_purchase_checks_item() public {
        Signed memory s = _sign(address(coordGame), coordGame.purchaseContext(SWORD));
        vm.expectRevert(BoundedVoxelVerseCoordination.ContextMismatch.selector);
        coordGame.boundedPurchase(s.intent, s.payload, s.sig, _rule(), new bytes32[](0), CROWN);
        coordGame.boundedPurchase(s.intent, s.payload, s.sig, _rule(), new bytes32[](0), SWORD);
        assertEq(coordGame.inventory(agent, SWORD), 1);
    }
}
