// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./AgentCoordination.sol";

/**
 * @title BoundedCoordination
 * @notice ERC-8001 coordination for purchases paid through BoundedAgentExecutor
 * @dev Executing a coordination here moves no funds: it only checks the ERC-8001 rules (Ready, not
 *      expired, payload as proposed, every acceptance still fresh) and marks it Executed. Only
 *      `game` may execute, and the game pays through the executor in the same transaction, so a
 *      coordination is paid for exactly once and no one else can use it up.
 */
contract BoundedCoordination is AgentCoordination {
    error NotGame();

    /// @notice The only contract that may execute coordinations here.
    address public immutable game;

    constructor(address _game) {
        game = _game;
    }

    function _executePayload(address[] memory, CoordinationPayload calldata, bytes calldata)
        internal
        view
        override
        returns (bool success, bytes memory result)
    {
        if (msg.sender != game) revert NotGame();
        return (true, "");
    }
}
