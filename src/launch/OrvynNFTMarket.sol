// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {AgentIdGate} from "./AgentIdGate.sol";

/// @title OrvynNFTMarket (BNB Smart Chain)
/// @notice Buy and sell NFTs (any ERC-721) for BNB. Only wallets holding a Binance Agent ID can
/// list, buy, make offers or accept them.
///
/// - **Listings** keep the NFT in the seller's wallet (they approve this contract). A sale checks
///   that the seller still owns it.
/// - **Offers** hold the buyer's BNB here until accepted, cancelled or expired (then the buyer takes
///   it back, Agent ID or not, paused or not).
/// - On every sale, Orvyn takes 2%, the collection's creator gets their royalty (ERC-2981, capped at
///   10%), and the seller gets the rest. A payment a wallet can't receive is kept for it to withdraw.
///
/// Who can do what (disclosed): the owner (Ownable2Step) can pause new listings, sales and offers
/// and change the treasury. The owner can't move anyone's NFTs or BNB. No upgrades.
contract OrvynNFTMarket is AgentIdGate, Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant FEE_BPS = 200;
    uint256 public constant MAX_ROYALTY_BPS = 1000;

    struct Listing {
        address seller;
        uint64 expiresAt; // 0: never
        bool active;
        address nft;
        uint256 tokenId;
        uint256 price;
    }

    struct Offer {
        address buyer;
        uint64 expiresAt;
        bool active;
        address nft;
        uint256 tokenId;
        uint256 amount;
    }

    address public treasury;
    uint256 public listingCount;
    uint256 public offerCount;
    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Offer) public offers;
    /// Each NFT has at most one live listing: a new one replaces the last, and a sale ends it.
    mapping(address => mapping(uint256 => uint256)) public currentListing;
    /// Payments that couldn't be sent, for their wallets to withdraw.
    mapping(address => uint256) public owed;

    event Listed(uint256 indexed id, address indexed seller, address indexed nft, uint256 tokenId, uint256 price, uint64 expiresAt);
    event ListingCancelled(uint256 indexed id);
    event Sold(uint256 indexed id, address indexed buyer, address indexed seller, address nft, uint256 tokenId, uint256 price, uint256 fee, uint256 royalty);
    event OfferMade(uint256 indexed id, address indexed buyer, address indexed nft, uint256 tokenId, uint256 amount, uint64 expiresAt);
    event OfferCancelled(uint256 indexed id);
    event OfferAccepted(uint256 indexed id, address indexed seller, address indexed buyer, address nft, uint256 tokenId, uint256 amount, uint256 fee, uint256 royalty);
    event Owed(address indexed to, uint256 amount);
    event TreasuryChanged(address treasury);

    error BadTreasury();
    error BadPrice();
    error NotOwner();
    error NotApproved();
    error Inactive();
    error Expired();
    error WrongPayment();
    error NotYours();
    error NothingOwed();
    error PayFailed();

    constructor(address registry, address treasury_, address owner_) AgentIdGate(registry) Ownable(owner_) {
        if (treasury_ == address(0)) revert BadTreasury();
        treasury = treasury_;
    }

    // ---------- listings ----------

    function list(address nft, uint256 tokenId, uint256 price, uint64 expiresAt) external onlyAgentId whenNotPaused returns (uint256 id) {
        if (price == 0) revert BadPrice();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert Expired();
        if (IERC721(nft).ownerOf(tokenId) != msg.sender) revert NotOwner();
        if (IERC721(nft).getApproved(tokenId) != address(this) && !IERC721(nft).isApprovedForAll(msg.sender, address(this))) revert NotApproved();
        id = ++listingCount;
        uint256 previous = currentListing[nft][tokenId];
        if (previous != 0 && listings[previous].active) {
            listings[previous].active = false;
            emit ListingCancelled(previous);
        }
        currentListing[nft][tokenId] = id;
        listings[id] = Listing(msg.sender, expiresAt, true, nft, tokenId, price);
        emit Listed(id, msg.sender, nft, tokenId, price, expiresAt);
    }

    function cancelListing(uint256 id) external {
        Listing storage l = listings[id];
        if (l.seller != msg.sender) revert NotYours();
        if (!l.active) revert Inactive();
        l.active = false;
        emit ListingCancelled(id);
    }

    function buy(uint256 id) external payable onlyAgentId whenNotPaused nonReentrant {
        Listing storage l = listings[id];
        if (!l.active) revert Inactive();
        if (l.expiresAt != 0 && block.timestamp >= l.expiresAt) revert Expired();
        if (msg.value != l.price) revert WrongPayment();
        (address seller, address nft, uint256 tokenId, uint256 price) = (l.seller, l.nft, l.tokenId, l.price);
        l.active = false;
        delete currentListing[nft][tokenId];
        if (IERC721(nft).ownerOf(tokenId) != seller) revert NotOwner();
        IERC721(nft).transferFrom(seller, msg.sender, tokenId);
        (uint256 fee, uint256 royalty) = _settle(nft, tokenId, price, seller);
        emit Sold(id, msg.sender, seller, nft, tokenId, price, fee, royalty);
    }

    // ---------- offers ----------

    function makeOffer(address nft, uint256 tokenId, uint64 expiresAt) external payable onlyAgentId whenNotPaused returns (uint256 id) {
        if (msg.value == 0) revert BadPrice();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert Expired();
        id = ++offerCount;
        offers[id] = Offer(msg.sender, expiresAt, true, nft, tokenId, msg.value);
        emit OfferMade(id, msg.sender, nft, tokenId, msg.value, expiresAt);
    }

    /// Take back an offer's BNB (always possible for the buyer).
    function cancelOffer(uint256 id) external nonReentrant {
        Offer storage o = offers[id];
        if (o.buyer != msg.sender) revert NotYours();
        if (!o.active) revert Inactive();
        o.active = false;
        emit OfferCancelled(id);
        _send(msg.sender, o.amount);
    }

    /// Sell your NFT to an offer. Approve this contract for it first.
    function acceptOffer(uint256 id) external onlyAgentId whenNotPaused nonReentrant {
        Offer storage o = offers[id];
        if (!o.active) revert Inactive();
        if (o.expiresAt != 0 && block.timestamp >= o.expiresAt) revert Expired();
        (address buyer, address nft, uint256 tokenId, uint256 amount) = (o.buyer, o.nft, o.tokenId, o.amount);
        if (IERC721(nft).ownerOf(tokenId) != msg.sender) revert NotOwner();
        o.active = false;
        uint256 listed = currentListing[nft][tokenId];
        if (listed != 0) {
            listings[listed].active = false;
            delete currentListing[nft][tokenId];
            emit ListingCancelled(listed);
        }
        IERC721(nft).transferFrom(msg.sender, buyer, tokenId);
        (uint256 fee, uint256 royalty) = _settle(nft, tokenId, amount, msg.sender);
        emit OfferAccepted(id, msg.sender, buyer, nft, tokenId, amount, fee, royalty);
    }

    function withdraw() external nonReentrant {
        uint256 amount = owed[msg.sender];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert PayFailed();
    }

    // ---------- owner ----------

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

    // ---------- money ----------

    function _settle(address nft, uint256 tokenId, uint256 amount, address seller) internal returns (uint256 fee, uint256 royalty) {
        fee = (amount * FEE_BPS) / 10_000;
        address receiver;
        try IERC2981(nft).royaltyInfo(tokenId, amount) returns (address r, uint256 a) {
            (receiver, royalty) = (r, a);
        } catch {}
        uint256 cap = (amount * MAX_ROYALTY_BPS) / 10_000;
        if (royalty > cap) royalty = cap;
        if (receiver == address(0) || receiver == seller) royalty = 0;
        _send(treasury, fee);
        _send(receiver, royalty);
        _send(seller, amount - fee - royalty);
    }

    /// Send BNB, or keep it for the wallet to withdraw if it can't receive it.
    function _send(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount, gas: 50_000}("");
        if (!ok) {
            owed[to] += amount;
            emit Owed(to, amount);
        }
    }
}
