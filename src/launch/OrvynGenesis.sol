// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC2981} from "@openzeppelin/contracts/token/common/ERC2981.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AgentIdGate} from "./AgentIdGate.sol";

/// @notice Orvyn Points on BNB Chain: what a wallet can spend now.
interface IOrvynPointsBalance {
    function balanceOf(address wallet) external view returns (uint256);
}

/// @title Orvyn Genesis (BNB Smart Chain)
/// @notice 1,111 NFTs, paid in ORVYN at a rising price: the first costs 11 ORVYN and each next one
/// 44 more (55, 99, ... up to 48,851 for the last).
///
/// To mint, a wallet must hold a Binance Agent ID and have at least 1,000 Orvyn Points on chain (in
/// OrvynPoints; minting doesn't spend them). Minting starts once the owner sets the ORVYN token, once.
/// A mint names the most it will pay, so a price that rose first can't take more than that.
///
/// Who can do what (disclosed): the owner (Ownable2Step) sets the ORVYN token once, can change the
/// metadata address until it's frozen, and the treasury that receives mint payments. Nobody can mint
/// outside these rules, change the price or supply, or take NFTs back. No upgrades.
contract OrvynGenesis is ERC721, ERC2981, AgentIdGate, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_SUPPLY = 1111;
    uint256 public constant FIRST_PRICE = 11e18;
    uint256 public constant STEP = 44e18;
    uint256 public constant MIN_POINTS = 1000;

    IOrvynPointsBalance public immutable points;
    IERC20 public orvyn;
    address public treasury;
    uint256 public totalMinted;
    string internal base;
    bool public frozen;

    event OrvynSet(address orvyn);
    event Minted(address indexed to, uint256 firstId, uint256 quantity, uint256 paid);
    event MetadataChanged(string baseURI);
    event MetadataFrozen();
    event TreasuryChanged(address treasury);

    error NotOpen();
    error AlreadySet();
    error NotEnoughPoints();
    error SoldOut();
    error TooExpensive();
    error BadConfig();
    error Frozen();

    constructor(address registry, address points_, address treasury_, address owner_, string memory baseURI_, uint96 royaltyBps)
        ERC721("Orvyn Genesis", "GENESIS")
        AgentIdGate(registry)
        Ownable(owner_)
    {
        if (treasury_ == address(0) || points_ == address(0)) revert BadConfig();
        points = IOrvynPointsBalance(points_);
        treasury = treasury_;
        base = baseURI_;
        if (royaltyBps > 0) _setDefaultRoyalty(treasury_, royaltyBps);
    }

    /// The price of the nth Genesis (1-based).
    function priceOf(uint256 n) public pure returns (uint256) {
        return FIRST_PRICE + STEP * (n - 1);
    }

    /// What the next `quantity` cost together, now.
    function costOf(uint256 quantity) public view returns (uint256) {
        if (quantity == 0) return 0;
        return quantity * FIRST_PRICE + STEP * (quantity * totalMinted + (quantity * (quantity - 1)) / 2);
    }

    /// Mint `quantity` to yourself, paying at most `maxCost` ORVYN (approve this contract first).
    function mint(uint256 quantity, uint256 maxCost) external onlyAgentId nonReentrant {
        if (address(orvyn) == address(0)) revert NotOpen();
        if (points.balanceOf(msg.sender) < MIN_POINTS) revert NotEnoughPoints();
        if (quantity == 0 || totalMinted + quantity > MAX_SUPPLY) revert SoldOut();
        uint256 cost = costOf(quantity);
        if (cost > maxCost) revert TooExpensive();
        uint256 first = totalMinted + 1;
        totalMinted += quantity;
        orvyn.safeTransferFrom(msg.sender, treasury, cost);
        for (uint256 i; i < quantity; ++i) {
            _mint(msg.sender, first + i);
        }
        emit Minted(msg.sender, first, quantity, cost);
    }

    function totalSupply() external view returns (uint256) {
        return totalMinted;
    }

    // ---------- owner ----------

    /// Set the ORVYN token, once: minting starts.
    function setOrvyn(address token) external onlyOwner {
        if (address(orvyn) != address(0)) revert AlreadySet();
        if (token == address(0)) revert BadConfig();
        orvyn = IERC20(token);
        emit OrvynSet(token);
    }

    function setBaseURI(string calldata uri) external onlyOwner {
        if (frozen) revert Frozen();
        base = uri;
        emit MetadataChanged(uri);
    }

    function freezeMetadata() external onlyOwner {
        frozen = true;
        emit MetadataFrozen();
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert BadConfig();
        treasury = t;
        emit TreasuryChanged(t);
    }

    function _baseURI() internal view override returns (string memory) {
        return base;
    }

    function supportsInterface(bytes4 id) public view override(ERC721, ERC2981) returns (bool) {
        return super.supportsInterface(id);
    }
}
