// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {AgentIdGate} from "./AgentIdGate.sol";

/// @title OrvynNFTMarket v2 (BNB Smart Chain)
/// @notice Buy and sell NFTs (any ERC-721) for BNB. Only wallets holding a Binance Agent ID can
/// list, buy, make offers or accept them.
///
/// - **Listings** keep the NFT in the seller's wallet (they approve this contract). A sale checks
///   that the seller still owns it. List several at once with `listMany`; each NFT has at most one
///   live listing.
/// - **Sweep**: `buyMany` buys a set of listings in one go, skips any that are gone, and sends back
///   the BNB it didn't spend.
/// - **Offers** on one NFT, or **collection offers** on any NFT of a collection (several at the same
///   price), hold the buyer's BNB here until accepted, cancelled or expired. The buyer can always
///   take back what's left, Agent ID or not, paused or not.
/// - On every sale, Orvyn takes 2%, the collection's creator gets their royalty (ERC-2981, capped at
///   10%), and the seller gets the rest. A payment a wallet can't receive is kept for it to withdraw.
///
/// Who can do what (disclosed): the owner (Ownable2Step) can pause new listings, sales and offers
/// and change the treasury. The owner can't move anyone's NFTs or BNB. No upgrades.
contract OrvynNFTMarket is AgentIdGate, Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant FEE_BPS = 200;
    uint256 public constant MAX_ROYALTY_BPS = 1000;
    uint256 public constant MAX_BATCH = 50;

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

    struct CollectionOffer {
        address buyer;
        uint64 expiresAt;
        uint32 remaining; // NFTs still wanted
        address nft;
        uint256 price; // per NFT
    }

    address public treasury;
    uint256 public listingCount;
    uint256 public offerCount;
    uint256 public collectionOfferCount;
    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Offer) public offers;
    mapping(uint256 => CollectionOffer) public collectionOffers;
    mapping(address => mapping(uint256 => uint256)) public currentListing;
    /// Payments that couldn't be sent, for their wallets to withdraw.
    mapping(address => uint256) public owed;

    event Listed(uint256 indexed id, address indexed seller, address indexed nft, uint256 tokenId, uint256 price, uint64 expiresAt);
    event ListingCancelled(uint256 indexed id);
    event Sold(uint256 indexed id, address indexed buyer, address indexed seller, address nft, uint256 tokenId, uint256 price, uint256 fee, uint256 royalty);
    event OfferMade(uint256 indexed id, address indexed buyer, address indexed nft, uint256 tokenId, uint256 amount, uint64 expiresAt);
    event OfferCancelled(uint256 indexed id);
    event OfferAccepted(uint256 indexed id, address indexed seller, address indexed buyer, address nft, uint256 tokenId, uint256 amount, uint256 fee, uint256 royalty);
    event CollectionOfferMade(uint256 indexed id, address indexed buyer, address indexed nft, uint256 price, uint32 quantity, uint64 expiresAt);
    event CollectionOfferCancelled(uint256 indexed id, uint256 refunded);
    event CollectionOfferAccepted(uint256 indexed id, address indexed seller, address indexed buyer, address nft, uint256 tokenId, uint256 price, uint256 fee, uint256 royalty);
    event Owed(address indexed to, uint256 amount);
    event TreasuryChanged(address treasury);

    error BadTreasury();
    error BadPrice();
    error BadBatch();
    error NotOwner();
    error NotApproved();
    error Inactive();
    error Expired();
    error WrongPayment();
    error NotYours();
    error NothingOwed();
    error PayFailed();
    error NothingBought();

    constructor(address registry, address treasury_, address owner_) AgentIdGate(registry) Ownable(owner_) {
        if (treasury_ == address(0)) revert BadTreasury();
        treasury = treasury_;
    }

    // ---------- listings ----------

    function list(address nft, uint256 tokenId, uint256 price, uint64 expiresAt) external onlyAgentId whenNotPaused returns (uint256) {
        return _list(nft, tokenId, price, expiresAt);
    }

    /// List several NFTs at once (up to 50), each at its own price.
    function listMany(address[] calldata nfts, uint256[] calldata tokenIds, uint256[] calldata prices, uint64 expiresAt)
        external
        onlyAgentId
        whenNotPaused
        returns (uint256[] memory ids)
    {
        uint256 n = nfts.length;
        if (n == 0 || n > MAX_BATCH || tokenIds.length != n || prices.length != n) revert BadBatch();
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = _list(nfts[i], tokenIds[i], prices[i], expiresAt);
        }
    }

    function _list(address nft, uint256 tokenId, uint256 price, uint64 expiresAt) internal returns (uint256 id) {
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

    function cancelListing(uint256 id) public {
        Listing storage l = listings[id];
        if (l.seller != msg.sender) revert NotYours();
        if (!l.active) revert Inactive();
        l.active = false;
        if (currentListing[l.nft][l.tokenId] == id) delete currentListing[l.nft][l.tokenId];
        emit ListingCancelled(id);
    }

    function cancelListings(uint256[] calldata ids) external {
        if (ids.length == 0 || ids.length > MAX_BATCH) revert BadBatch();
        for (uint256 i; i < ids.length; ++i) {
            cancelListing(ids[i]);
        }
    }

    function buy(uint256 id) external payable onlyAgentId whenNotPaused nonReentrant {
        Listing storage l = listings[id];
        if (msg.value != l.price) revert WrongPayment();
        if (!_available(l)) revert Inactive();
        _buy(id, l);
    }

    /// Sweep: buy these listings (up to 50). Any that are gone are skipped, and what isn't spent is
    /// sent back.
    function buyMany(uint256[] calldata ids) external payable onlyAgentId whenNotPaused nonReentrant returns (uint256 bought) {
        if (ids.length == 0 || ids.length > MAX_BATCH) revert BadBatch();
        uint256 left = msg.value;
        for (uint256 i; i < ids.length; ++i) {
            Listing storage l = listings[ids[i]];
            if (!_available(l) || l.price > left) continue;
            left -= l.price;
            _buy(ids[i], l);
            ++bought;
        }
        if (bought == 0) revert NothingBought();
        if (left > 0) _send(msg.sender, left);
    }

    function _available(Listing storage l) internal view returns (bool) {
        if (!l.active || (l.expiresAt != 0 && block.timestamp >= l.expiresAt) || l.seller == msg.sender) return false;
        try IERC721(l.nft).ownerOf(l.tokenId) returns (address o) {
            return o == l.seller;
        } catch {
            return false;
        }
    }

    function _buy(uint256 id, Listing storage l) internal {
        (address seller, address nft, uint256 tokenId, uint256 price) = (l.seller, l.nft, l.tokenId, l.price);
        l.active = false;
        delete currentListing[nft][tokenId];
        IERC721(nft).transferFrom(seller, msg.sender, tokenId);
        (uint256 fee, uint256 royalty) = _settle(nft, tokenId, price, seller);
        emit Sold(id, msg.sender, seller, nft, tokenId, price, fee, royalty);
    }

    // ---------- offers on one NFT ----------

    function makeOffer(address nft, uint256 tokenId, uint64 expiresAt) external payable onlyAgentId whenNotPaused returns (uint256 id) {
        if (msg.value == 0) revert BadPrice();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert Expired();
        id = ++offerCount;
        offers[id] = Offer(msg.sender, expiresAt, true, nft, tokenId, msg.value);
        emit OfferMade(id, msg.sender, nft, tokenId, msg.value, expiresAt);
    }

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
        _endListing(nft, tokenId);
        IERC721(nft).transferFrom(msg.sender, buyer, tokenId);
        (uint256 fee, uint256 royalty) = _settle(nft, tokenId, amount, msg.sender);
        emit OfferAccepted(id, msg.sender, buyer, nft, tokenId, amount, fee, royalty);
    }

    // ---------- collection offers ----------

    /// Offer `price` each for up to `quantity` NFTs of a collection. Send price x quantity.
    function makeCollectionOffer(address nft, uint256 price, uint32 quantity, uint64 expiresAt) external payable onlyAgentId whenNotPaused returns (uint256 id) {
        if (price == 0 || quantity == 0 || quantity > 1000) revert BadPrice();
        if (msg.value != price * quantity) revert WrongPayment();
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert Expired();
        id = ++collectionOfferCount;
        collectionOffers[id] = CollectionOffer(msg.sender, expiresAt, quantity, nft, price);
        emit CollectionOfferMade(id, msg.sender, nft, price, quantity, expiresAt);
    }

    /// Take back what's left of a collection offer.
    function cancelCollectionOffer(uint256 id) external nonReentrant {
        CollectionOffer storage o = collectionOffers[id];
        if (o.buyer != msg.sender) revert NotYours();
        if (o.remaining == 0) revert Inactive();
        uint256 refund = o.price * o.remaining;
        o.remaining = 0;
        emit CollectionOfferCancelled(id, refund);
        _send(msg.sender, refund);
    }

    /// Sell one of your NFTs from the collection to a collection offer. Approve this contract first.
    function acceptCollectionOffer(uint256 id, uint256 tokenId) external onlyAgentId whenNotPaused nonReentrant {
        CollectionOffer storage o = collectionOffers[id];
        if (o.remaining == 0) revert Inactive();
        if (o.expiresAt != 0 && block.timestamp >= o.expiresAt) revert Expired();
        (address buyer, address nft, uint256 price) = (o.buyer, o.nft, o.price);
        if (IERC721(nft).ownerOf(tokenId) != msg.sender) revert NotOwner();
        o.remaining -= 1;
        _endListing(nft, tokenId);
        IERC721(nft).transferFrom(msg.sender, buyer, tokenId);
        (uint256 fee, uint256 royalty) = _settle(nft, tokenId, price, msg.sender);
        emit CollectionOfferAccepted(id, msg.sender, buyer, nft, tokenId, price, fee, royalty);
    }

    function _endListing(address nft, uint256 tokenId) internal {
        uint256 listed = currentListing[nft][tokenId];
        if (listed != 0) {
            listings[listed].active = false;
            delete currentListing[nft][tokenId];
            emit ListingCancelled(listed);
        }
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
