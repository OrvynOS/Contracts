// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockAgentId, Rejecter} from "./Mocks.sol";
import {MockPoints} from "./OrvynGenesis.t.sol";
import {AgentIdGate} from "../src/launch/AgentIdGate.sol";
import {OrvynNFTLaunchpad} from "../src/launch/OrvynNFTLaunchpad.sol";
import {OrvynNFTCollection} from "../src/launch/OrvynNFTCollection.sol";
import {OrvynNFTMarket} from "../src/launch/OrvynNFTMarket.sol";

contract OrvynNFTTest is Test {
    MockAgentId ids;
    MockPoints pts;
    OrvynNFTLaunchpad pad;
    OrvynNFTMarket market;
    address owner = address(0x0A11);
    address treasury = address(0x7EA5);
    address alice = address(0xA11CE); // creator
    address bob = address(0xB0B0); // collector
    address carol = address(0xCA201);
    address agent = address(0xA6E7); // alice's agent: no Agent ID of its own
    address nobody = address(0x0BAD);

    function setUp() public {
        ids = new MockAgentId();
        ids.set(alice, true);
        ids.set(bob, true);
        ids.set(carol, true);
        pts = new MockPoints();
        pad = new OrvynNFTLaunchpad(address(ids), address(pts), treasury, owner);
        market = new OrvynNFTMarket(address(ids), treasury, owner);
        vm.deal(bob, 100 ether);
        vm.deal(carol, 100 ether);
        vm.deal(nobody, 100 ether);
    }

    function config(uint256 price) internal view returns (OrvynNFTCollection.Config memory) {
        return OrvynNFTCollection.Config({mode: price == 0 ? OrvynNFTCollection.Mode.Free : OrvynNFTCollection.Mode.Fixed, step: 0, maxSupply: 5, maxPerWallet: 3, mintStart: uint64(block.timestamp), mintEnd: 0, price: price, royaltyBps: 500, minPoints: 0, baseURI: "https://app.orvyn.cash/nft/x/"});
    }

    function make(uint256 price, address creator) internal returns (OrvynNFTCollection c) {
        vm.prank(alice);
        c = OrvynNFTCollection(pad.create("Orbs", "ORB", config(price), creator));
    }

    function test_onlyAgentIdHoldersCreate() public {
        vm.prank(nobody);
        vm.expectRevert(AgentIdGate.NoAgentId.selector);
        pad.create("X", "X", config(0), address(0));
        OrvynNFTCollection c = make(0, address(0));
        assertEq(c.creator(), alice, "defaults to the wallet that made it");
        assertTrue(pad.isCollection(address(c)));
        assertEq(pad.collectionCount(), 1);
        // the implementation can't be taken over
        OrvynNFTCollection impl = OrvynNFTCollection(pad.implementation());
        vm.expectRevert();
        impl.initialize("X", "X", config(0), nobody);
        // and a clone can't be initialized twice
        vm.expectRevert();
        c.initialize("X", "X", config(0), nobody);
    }

    function test_paidMintSplitsAndLimits() public {
        OrvynNFTCollection c = make(1 ether, agent);
        vm.prank(nobody);
        vm.expectRevert(OrvynNFTCollection.NoAgentIdHolder.selector);
        c.mint{value: 1 ether}(1);
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.WrongPayment.selector);
        c.mint{value: 1.5 ether}(2);
        vm.prank(bob);
        c.mint{value: 2 ether}(2);
        assertEq(c.ownerOf(1), bob);
        assertEq(c.ownerOf(2), bob);
        assertEq(c.balanceOf(bob), 2);
        assertEq(treasury.balance, 0.04 ether, "2% to Orvyn");
        assertEq(agent.balance, 1.96 ether, "the rest to the creator, who can be their agent");
        assertEq(c.tokenURI(2), "https://app.orvyn.cash/nft/x/2");
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.OverWalletLimit.selector);
        c.mint{value: 2 ether}(2);
        vm.prank(carol);
        c.mint{value: 3 ether}(3);
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.SoldOut.selector);
        c.mint{value: 1 ether}(1);
        assertEq(c.totalSupply(), 5);
    }

    function test_creatorControls() public {
        OrvynNFTCollection c = make(0, address(0));
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.NotCreator.selector);
        c.setBaseURI("x");
        vm.startPrank(alice);
        c.setMint(0, 0, uint64(block.timestamp + 1 days), 0);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.NotOpen.selector);
        c.mint(1);
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        c.mint(1);
        vm.startPrank(alice);
        c.freezeMetadata();
        vm.expectRevert(OrvynNFTCollection.Frozen.selector);
        c.setBaseURI("y");
        c.setCreator(carol);
        vm.stopPrank();
        (address r, uint256 a) = c.royaltyInfo(1, 1 ether);
        assertEq(r, carol, "royalties follow the creator");
        assertEq(a, 0.05 ether);
    }

    function test_pauseStopsNewCollectionsOnly() public {
        OrvynNFTCollection c = make(0, address(0));
        vm.prank(alice);
        vm.expectRevert();
        pad.pause();
        vm.prank(owner);
        pad.pause();
        vm.prank(alice);
        vm.expectRevert();
        pad.create("X", "X", config(0), address(0));
        vm.prank(bob);
        c.mint(1);
    }

    // ---------- market ----------

    function minted() internal returns (OrvynNFTCollection c) {
        c = make(0, address(0));
        vm.prank(bob);
        c.mint(2);
    }

    function test_listAndBuy() public {
        OrvynNFTCollection c = minted();
        vm.prank(bob);
        vm.expectRevert(OrvynNFTMarket.NotApproved.selector);
        market.list(address(c), 1, 1 ether, 0);
        vm.startPrank(bob);
        c.setApprovalForAll(address(market), true);
        uint256 id = market.list(address(c), 1, 1 ether, 0);
        vm.stopPrank();
        vm.prank(nobody);
        vm.expectRevert(AgentIdGate.NoAgentId.selector);
        market.buy{value: 1 ether}(id);
        uint256 before = bob.balance;
        vm.prank(carol);
        market.buy{value: 1 ether}(id);
        assertEq(c.ownerOf(1), carol);
        assertEq(treasury.balance, 0.02 ether, "2% to Orvyn");
        assertEq(alice.balance, 0.05 ether, "5% royalty to the creator");
        assertEq(bob.balance - before, 0.93 ether);
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.buy{value: 1 ether}(id);
    }

    function test_staleListingAndCancel() public {
        OrvynNFTCollection c = minted();
        vm.startPrank(bob);
        c.setApprovalForAll(address(market), true);
        uint256 id = market.list(address(c), 1, 1 ether, uint64(block.timestamp + 1 hours));
        uint256 id2 = market.list(address(c), 2, 1 ether, 0);
        c.transferFrom(bob, carol, 2); // sold elsewhere
        vm.stopPrank();
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.buy{value: 1 ether}(id2);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.buy{value: 1 ether}(id);
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.NotYours.selector);
        market.cancelListing(id);
        vm.prank(bob);
        market.cancelListing(id);
    }

    function test_offers() public {
        OrvynNFTCollection c = minted();
        vm.prank(carol);
        uint256 id = market.makeOffer{value: 2 ether}(address(c), 1, 0);
        assertEq(address(market).balance, 2 ether);
        vm.prank(alice);
        vm.expectRevert(OrvynNFTMarket.NotOwner.selector);
        market.acceptOffer(id);
        vm.startPrank(bob);
        c.approve(address(market), 1);
        market.acceptOffer(id);
        vm.stopPrank();
        assertEq(c.ownerOf(1), carol);
        assertEq(treasury.balance, 0.04 ether);
        assertEq(alice.balance, 0.1 ether);
        assertEq(address(market).balance, 0);
        // cancelling gives it back, even without an Agent ID any more, even paused
        vm.prank(carol);
        uint256 id2 = market.makeOffer{value: 1 ether}(address(c), 2, 0);
        ids.set(carol, false);
        vm.prank(owner);
        market.pause();
        uint256 before = carol.balance;
        vm.prank(carol);
        market.cancelOffer(id2);
        assertEq(carol.balance - before, 1 ether);
    }

    function test_paymentsThatBounceAreKept() public {
        Rejecter seller = new Rejecter();
        ids.set(address(seller), true);
        OrvynNFTCollection c = make(0, address(0));
        seller.exec(address(c), 0, abi.encodeCall(OrvynNFTCollection.mint, (1)));
        seller.exec(address(c), 0, abi.encodeWithSignature("setApprovalForAll(address,bool)", address(market), true));
        bytes memory ret = seller.exec(address(market), 0, abi.encodeCall(OrvynNFTMarket.list, (address(c), 1, 1 ether, 0)));
        uint256 id = abi.decode(ret, (uint256));
        vm.prank(bob);
        market.buy{value: 1 ether}(id);
        assertEq(market.owed(address(seller)), 0.93 ether, "kept for the seller");
        assertEq(c.ownerOf(1), bob);
    }
    function test_oldListingsDontComeBack() public {
        OrvynNFTCollection c = minted();
        vm.startPrank(bob);
        c.setApprovalForAll(address(market), true);
        uint256 cheap = market.list(address(c), 1, 1 ether, 0);
        uint256 dear = market.list(address(c), 1, 5 ether, 0);
        vm.stopPrank();
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.buy{value: 1 ether}(cheap);
        // sold to an offer: the listing ends too, and stays ended if the NFT comes back
        vm.prank(carol);
        uint256 offer = market.makeOffer{value: 2 ether}(address(c), 1, 0);
        vm.prank(bob);
        market.acceptOffer(offer);
        vm.prank(carol);
        c.transferFrom(carol, bob, 1);
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.buy{value: 5 ether}(dear);
    }
    function test_risingPrice() public {
        OrvynNFTCollection.Config memory c = config(0);
        (c.mode, c.price, c.step, c.maxPerWallet) = (OrvynNFTCollection.Mode.Rising, 1 ether, 0.5 ether, 0);
        vm.prank(alice);
        OrvynNFTCollection col = OrvynNFTCollection(pad.create("Up", "UP", c, address(0)));
        assertEq(col.costOf(1), 1 ether);
        assertEq(col.costOf(3), 1 ether + 1.5 ether + 2 ether);
        vm.prank(bob);
        col.mint{value: 4.5 ether}(3);
        assertEq(col.costOf(1), 2.5 ether, "the 4th costs 1 + 3 x 0.5");
        uint256 before = carol.balance;
        vm.prank(carol);
        col.mint{value: 10 ether}(1);
        assertEq(before - carol.balance, 2.5 ether, "overpayment comes back");
        // modes keep their shape
        c.mode = OrvynNFTCollection.Mode.Fixed;
        vm.prank(alice);
        vm.expectRevert(OrvynNFTCollection.BadConfig.selector);
        pad.create("X", "X", c, address(0));
        vm.prank(alice);
        vm.expectRevert(OrvynNFTCollection.BadConfig.selector);
        col.setMint(1 ether, 0, 0, 0);
    }
    function test_creatorAsksForPoints() public {
        OrvynNFTCollection.Config memory c = config(0);
        c.minPoints = 500;
        vm.prank(alice);
        OrvynNFTCollection col = OrvynNFTCollection(pad.create("Club", "CLUB", c, address(0)));
        pts.set(bob, 499);
        vm.prank(bob);
        vm.expectRevert(OrvynNFTCollection.NotEnoughPoints.selector);
        col.mint(1);
        pts.set(bob, 500);
        vm.prank(bob);
        col.mint(1);
        assertEq(pts.balanceOf(bob), 500, "minting doesn't spend points");
    }
    function test_listManyAndSweep() public {
        OrvynNFTCollection c = make(0, address(0));
        vm.prank(bob);
        c.mint(3);
        address[] memory nfts = new address[](3);
        uint256[] memory tokenIds = new uint256[](3);
        uint256[] memory prices = new uint256[](3);
        for (uint256 i; i < 3; ++i) {
            (nfts[i], tokenIds[i], prices[i]) = (address(c), i + 1, (i + 1) * 1 ether);
        }
        vm.startPrank(bob);
        c.setApprovalForAll(address(market), true);
        uint256[] memory ids = market.listMany(nfts, tokenIds, prices, 0);
        c.transferFrom(bob, alice, 2); // one goes elsewhere
        vm.stopPrank();
        uint256 before = carol.balance;
        vm.prank(carol);
        uint256 bought = market.buyMany{value: 10 ether}(ids);
        assertEq(bought, 2, "the one that went is skipped");
        assertEq(c.ownerOf(1), carol);
        assertEq(c.ownerOf(3), carol);
        assertEq(before - carol.balance, 4 ether, "1 + 3, the rest sent back");
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.NothingBought.selector);
        market.buyMany{value: 10 ether}(ids);
    }

    function test_collectionOffers() public {
        OrvynNFTCollection c = make(0, address(0));
        vm.prank(bob);
        c.mint(3);
        vm.prank(carol);
        vm.expectRevert(OrvynNFTMarket.WrongPayment.selector);
        market.makeCollectionOffer{value: 1 ether}(address(c), 1 ether, 2, 0);
        vm.prank(carol);
        uint256 id = market.makeCollectionOffer{value: 2 ether}(address(c), 1 ether, 2, 0);
        vm.startPrank(bob);
        c.setApprovalForAll(address(market), true);
        market.list(address(c), 2, 5 ether, 0);
        market.acceptCollectionOffer(id, 1);
        market.acceptCollectionOffer(id, 2);
        vm.expectRevert(OrvynNFTMarket.Inactive.selector);
        market.acceptCollectionOffer(id, 3);
        vm.stopPrank();
        assertEq(c.ownerOf(1), carol);
        assertEq(c.ownerOf(2), carol);
        assertEq(market.currentListing(address(c), 2), 0, "selling to the offer ends the listing");
        assertEq(treasury.balance, 0.04 ether);
        // the rest comes back
        vm.prank(carol);
        uint256 id2 = market.makeCollectionOffer{value: 3 ether}(address(c), 1 ether, 3, 0);
        vm.prank(bob);
        market.acceptCollectionOffer(id2, 3);
        uint256 before = carol.balance;
        vm.prank(carol);
        market.cancelCollectionOffer(id2);
        assertEq(carol.balance - before, 2 ether);
    }
}
