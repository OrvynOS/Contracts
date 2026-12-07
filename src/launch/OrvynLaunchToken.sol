// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title OrvynLaunchToken
/// @notice A token launched on Orvyn: a plain ERC-20 with a fixed supply of 1,000,000,000, all of
/// it minted once to the launcher, which puts it in its PancakeSwap pool. No owner, no tax, no
/// minting, no blacklist, no upgrades.
contract OrvynLaunchToken is ERC20 {
    /// Where the launch page and image live (an Orvyn URL or ipfs://).
    string public meta;

    constructor(string memory name_, string memory symbol_, string memory meta_, uint256 supply, address to) ERC20(name_, symbol_) {
        meta = meta_;
        _mint(to, supply);
    }
}
