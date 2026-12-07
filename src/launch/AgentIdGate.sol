// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Binance Agent ID (`name.ai`): a non-transferable ERC-721 on BNB Chain, one per person,
/// held in their Binance Agentic Wallet.
interface IAgentIdRegistry {
    function balanceOf(address owner) external view returns (uint256);
}

/// @notice Only wallets that hold a Binance Agent ID get through `onlyAgentId`.
abstract contract AgentIdGate {
    IAgentIdRegistry public immutable agentId;

    error NoAgentId();

    constructor(address registry) {
        agentId = IAgentIdRegistry(registry);
    }

    modifier onlyAgentId() {
        if (agentId.balanceOf(msg.sender) == 0) revert NoAgentId();
        _;
    }
}
