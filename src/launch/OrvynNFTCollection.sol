// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ERC721Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol";
import {ERC2981Upgradeable} from "@openzeppelin/contracts-upgradeable/token/common/ERC2981Upgradeable.sol";
import {IAgentIdRegistry} from "./AgentIdGate.sol";

interface IPointsBalance {
    function balanceOf(address wallet) external view returns (uint256);
}

interface ILaunchpad {
    function agentId() external view returns (IAgentIdRegistry);
    function points() external view returns (IPointsBalance);
    function treasury() external view returns (address);
}

/// @title OrvynNFTCollection (BNB Smart Chain)
/// @notice An NFT collection made on the Orvyn NFT launchpad. Every collection is a minimal-proxy
/// clone of one implementation, so none of them can be upgraded.
///
/// Minting is open to wallets holding a Binance Agent ID (and, if the creator asks for it, at least
/// `minPoints` Orvyn Points on chain, which minting doesn't spend), in BNB, within its mint window, up to its
/// supply and per-wallet limit. A collection is **free**, at a **fixed** price, or **rising**: an
/// arithmetic progression where the nth NFT costs `price + step * (n - 1)`. Orvyn takes 2% of each paid mint and the
/// creator gets the rest straight away. Creators earn a royalty on resales (ERC-2981, at most 10%).
///
/// Who can do what (disclosed): the creator can change the price (not the mode), the mint window and the metadata
/// address (until they freeze it), and hand the collection to another wallet. Nobody can mint
/// outside these rules, take NFTs back or change the supply.
contract OrvynNFTCollection is Initializable, ERC721Upgradeable, ERC2981Upgradeable {
    uint256 public constant FEE_BPS = 200;
    uint96 public constant MAX_ROYALTY_BPS = 1000;

    enum Mode {
        Free,
        Fixed,
        Rising
    }

    struct Config {
        Mode mode;
        uint64 maxSupply;
        uint64 maxPerWallet; // 0: no limit
        uint64 mintStart; // unix seconds
        uint64 mintEnd; // 0: no end
        uint256 price; // wei of BNB: the fixed price, or the first NFT's when rising
        uint256 step; // rising: how much more each next NFT costs
        uint96 royaltyBps;
        uint256 minPoints; // Orvyn Points a wallet needs to mint; 0: none. Set once, at launch
        string baseURI;
    }

    ILaunchpad public launchpad;
    address public creator;
    uint64 public maxSupply;
    uint64 public maxPerWallet;
    uint64 public mintStart;
    uint64 public mintEnd;
    uint64 public totalMinted;
    bool public frozen;
    Mode public mode;
    uint256 public price;
    uint256 public step;
    uint256 public minPoints;
    string internal base;
    mapping(address => uint64) public mintedBy;

    event Minted(address indexed to, uint256 firstId, uint64 quantity, uint256 paid);
    event MintChanged(uint256 price, uint256 step, uint64 mintStart, uint64 mintEnd);
    event MetadataChanged(string baseURI);
    event MetadataFrozen();
    event CreatorChanged(address indexed creator);

    error NoAgentIdHolder();
    error NotEnoughPoints();
    error NotCreator();
    error BadConfig();
    error NotOpen();
    error SoldOut();
    error OverWalletLimit();
    error WrongPayment();
    error Frozen();
    error PayFailed();

    modifier onlyCreator() {
        if (msg.sender != creator) revert NotCreator();
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(string calldata name_, string calldata symbol_, Config calldata c, address creator_) external initializer {
        if (c.maxSupply == 0 || c.royaltyBps > MAX_ROYALTY_BPS || creator_ == address(0) || (c.mintEnd != 0 && c.mintEnd <= c.mintStart)) revert BadConfig();
        _checkPricing(c.mode, c.price, c.step);
        __ERC721_init(name_, symbol_);
        __ERC2981_init();
        launchpad = ILaunchpad(msg.sender);
        creator = creator_;
        maxSupply = c.maxSupply;
        maxPerWallet = c.maxPerWallet;
        mintStart = c.mintStart;
        mintEnd = c.mintEnd;
        mode = c.mode;
        price = c.price;
        step = c.step;
        minPoints = c.minPoints;
        base = c.baseURI;
        if (c.royaltyBps > 0) _setDefaultRoyalty(creator_, c.royaltyBps);
    }

    function _checkPricing(Mode m, uint256 p, uint256 s) internal pure {
        if ((m == Mode.Free && (p != 0 || s != 0)) || (m == Mode.Fixed && (p == 0 || s != 0)) || (m == Mode.Rising && s == 0)) revert BadConfig();
    }

    /// What the next `quantity` NFTs cost together, now.
    function costOf(uint64 quantity) public view returns (uint256) {
        uint256 q = quantity;
        if (q == 0) return 0;
        // sum of price + step * i, for i = totalMinted .. totalMinted + q - 1
        return q * price + step * (q * totalMinted + (q * (q - 1)) / 2);
    }

    /// Mint `quantity` NFTs to yourself. Your wallet must hold a Binance Agent ID. Send at least
    /// `costOf(quantity)`: anything over it (if someone minted first) is sent back.
    function mint(uint64 quantity) external payable {
        if (launchpad.agentId().balanceOf(msg.sender) == 0) revert NoAgentIdHolder();
        if (minPoints != 0 && launchpad.points().balanceOf(msg.sender) < minPoints) revert NotEnoughPoints();
        if (block.timestamp < mintStart || (mintEnd != 0 && block.timestamp >= mintEnd)) revert NotOpen();
        if (quantity == 0 || totalMinted + quantity > maxSupply) revert SoldOut();
        if (maxPerWallet != 0 && mintedBy[msg.sender] + quantity > maxPerWallet) revert OverWalletLimit();
        uint256 cost = costOf(quantity);
        if (msg.value < cost) revert WrongPayment();
        uint256 first = totalMinted + 1;
        totalMinted += quantity;
        mintedBy[msg.sender] += quantity;
        for (uint256 i; i < quantity; ++i) {
            _mint(msg.sender, first + i);
        }
        if (cost > 0) {
            uint256 fee = (cost * FEE_BPS) / 10_000;
            _pay(launchpad.treasury(), fee);
            _pay(creator, cost - fee);
        }
        if (msg.value > cost) _pay(msg.sender, msg.value - cost);
        emit Minted(msg.sender, first, quantity, cost);
    }

    function setMint(uint256 price_, uint256 step_, uint64 start, uint64 end) external onlyCreator {
        if (end != 0 && end <= start) revert BadConfig();
        _checkPricing(mode, price_, step_);
        price = price_;
        step = step_;
        mintStart = start;
        mintEnd = end;
        emit MintChanged(price_, step_, start, end);
    }

    function setBaseURI(string calldata uri) external onlyCreator {
        if (frozen) revert Frozen();
        base = uri;
        emit MetadataChanged(uri);
    }

    function freezeMetadata() external onlyCreator {
        frozen = true;
        emit MetadataFrozen();
    }

    /// Hand the collection (mint proceeds and royalties) to another wallet.
    function setCreator(address next) external onlyCreator {
        if (next == address(0)) revert BadConfig();
        creator = next;
        (, uint256 bps) = royaltyInfo(0, 10_000);
        if (bps > 0) _setDefaultRoyalty(next, uint96(bps));
        emit CreatorChanged(next);
    }

    function totalSupply() external view returns (uint256) {
        return totalMinted;
    }

    function _baseURI() internal view override returns (string memory) {
        return base;
    }

    function _pay(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert PayFailed();
    }

    function supportsInterface(bytes4 id) public view override(ERC721Upgradeable, ERC2981Upgradeable) returns (bool) {
        return super.supportsInterface(id);
    }
}
