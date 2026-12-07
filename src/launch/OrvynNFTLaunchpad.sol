// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {AgentIdGate} from "./AgentIdGate.sol";
import {OrvynNFTCollection, IPointsBalance} from "./OrvynNFTCollection.sol";

/// @title OrvynNFTLaunchpad (BNB Smart Chain)
/// @notice Make an NFT collection, free. Only wallets holding a Binance Agent ID can make one or
/// mint from one. Each collection is a clone of one fixed implementation (no upgrades).
///
/// Who can do what (disclosed): the owner (Ownable2Step) can pause making new collections and
/// change the treasury that receives Orvyn's 2% of paid mints. Existing collections keep working
/// when paused. The owner can't touch any collection, its NFTs or its creator's money.
contract OrvynNFTLaunchpad is AgentIdGate, Ownable2Step, Pausable {
    address public immutable implementation;
    /// OrvynPoints: collections can ask minters for a number of Orvyn Points.
    IPointsBalance public immutable points;
    address public treasury;
    address[] public collections;
    mapping(address => bool) public isCollection;

    event CollectionCreated(address indexed collection, address indexed creator, address indexed by, string name, string symbol, uint64 maxSupply, uint256 price);
    event TreasuryChanged(address treasury);

    error BadTreasury();

    constructor(address registry, address points_, address treasury_, address owner_) AgentIdGate(registry) Ownable(owner_) {
        if (treasury_ == address(0) || points_ == address(0)) revert BadTreasury();
        points = IPointsBalance(points_);
        implementation = address(new OrvynNFTCollection());
        treasury = treasury_;
    }

    /// Make a collection. `creator` gets the mint money and royalties: you, or a wallet you name
    /// (your agent's, say).
    function create(string calldata name, string calldata symbol, OrvynNFTCollection.Config calldata c, address creator)
        external
        onlyAgentId
        whenNotPaused
        returns (address collection)
    {
        if (creator == address(0)) creator = msg.sender;
        collection = Clones.clone(implementation);
        OrvynNFTCollection(collection).initialize(name, symbol, c, creator);
        collections.push(collection);
        isCollection[collection] = true;
        emit CollectionCreated(collection, creator, msg.sender, name, symbol, c.maxSupply, c.price);
    }

    function collectionCount() external view returns (uint256) {
        return collections.length;
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert BadTreasury();
        treasury = t;
        emit TreasuryChanged(t);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }
}
