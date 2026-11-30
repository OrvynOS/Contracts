// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OrvynMarket} from "../src/OrvynMarket.sol";
import {MockERC20, FeeOnTransferERC20} from "./Mocks.sol";

contract OrvynMarketTest is Test {
    OrvynMarket m;
    MockERC20 usdt;
    uint256 signerKey = 0x51;
    address owner = makeAddr("owner");
    address buyer = makeAddr("buyer agent");
    address seller = makeAddr("house seller");
    address verifier = makeAddr("verifier");
    address lawyer = makeAddr("lawyer");
    address inspector = makeAddr("inspector");
    address stranger = makeAddr("stranger");
    uint64 constant T0 = 1_700_000_000;
    uint256 constant HOUSE = 200_000e18;

    function setUp() public {
        vm.warp(T0);
        usdt = new MockERC20("USDT");
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdt);
        m = new OrvynMarket(owner, vm.addr(signerKey), tokens);
        usdt.mint(buyer, 1_000_000e18);
        vm.prank(buyer);
        usdt.approve(address(m), type(uint256).max);
    }

    function terms(bytes32 id, OrvynMarket.Kind kind, uint256 amount, uint16 fee, uint8 n, address v) internal view returns (OrvynMarket.Terms memory) {
        return OrvynMarket.Terms(id, buyer, seller, v, address(usdt), amount, kind, fee, n, T0 + 60 days, 3 days, keccak256("text"), T0 + 1 hours);
    }

    function sign(OrvynMarket.Terms memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, m.quoteHash(t));
        return abi.encodePacked(r, s, v);
    }

    function open(OrvynMarket.Terms memory t) internal returns (bytes32) {
        bytes memory q = sign(t);
        vm.prank(buyer);
        m.fund(t, q);
        vm.prank(seller);
        m.accept(t.id);
        return t.id;
    }

    function house() internal returns (bytes32 id) {
        id = open(terms("house", OrvynMarket.Kind.Asset, HOUSE, 50, 2, verifier));
        vm.startPrank(buyer);
        m.nameAttestor(id, 0, lawyer);
        m.nameAttestor(id, 1, inspector);
        vm.stopPrank();
        vm.startPrank(seller);
        m.agreeAttestor(id, 0, lawyer);
        m.agreeAttestor(id, 1, inspector);
        vm.stopPrank();
    }

    function work(address v) internal returns (bytes32) {
        return open(terms("work", OrvynMarket.Kind.Work, 100e18, 1_000, 0, v));
    }

    function status(bytes32 id) internal view returns (OrvynMarket.Status) {
        return m.getDeal(id).status;
    }

    // ---------- the house ----------

    function test_houseBoughtAfterBothChecksPass() public {
        bytes32 id = house();
        vm.prank(lawyer);
        m.attest(id, 0, true, keccak256("title ok"));
        vm.prank(inspector);
        m.attest(id, 1, true, keccak256("sound"));
        vm.prank(seller);
        m.deliver(id, keccak256("deed"));
        vm.prank(buyer);
        m.approve(id);
        assertEq(usdt.balanceOf(seller), HOUSE - 1_000e18, "0.5%");
        assertEq(m.fees(address(usdt)), 1_000e18);
    }

    function test_badTitleGivesTheBuyerEverythingBack() public {
        bytes32 id = house();
        vm.prank(lawyer);
        m.attest(id, 0, false, keccak256("lien"));
        // the seller can't stall it with a dispute
        vm.prank(seller);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.dispute(id);
        vm.prank(buyer);
        m.refund(id);
        assertEq(usdt.balanceOf(buyer), 1_000_000e18);
    }

    function test_assetsNeverReleaseOnATimer() public {
        bytes32 id = house();
        vm.prank(lawyer);
        m.attest(id, 0, true, 0);
        vm.prank(inspector);
        m.attest(id, 1, true, 0);
        vm.prank(seller);
        m.deliver(id, 0);
        vm.warp(T0 + 400 days);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.release(id);
        // but the money isn't stuck: the seller can take it to the verifier
        vm.prank(seller);
        m.dispute(id);
        vm.prank(verifier);
        m.rule(id, 10_000);
        vm.warp(block.timestamp + 3 days + 1);
        m.execute(id);
        assertEq(usdt.balanceOf(seller), HOUSE - 1_000e18);
    }

    function test_onlyTheNamedAttestorOnceAndNeverAParty() public {
        bytes32 id = house();
        vm.prank(stranger);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.attest(id, 0, true, 0);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(OrvynMarket.Bad.selector, "attestor"));
        m.nameAttestor(id, 0, seller);
        vm.prank(lawyer);
        m.attest(id, 0, false, 0);
        vm.prank(lawyer);
        vm.expectRevert(OrvynMarket.WrongStatus.selector);
        m.attest(id, 0, true, 0);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(OrvynMarket.Bad.selector, "condition"));
        m.nameAttestor(id, 0, stranger);
    }

    /// The attack: take delivery, then have your own second wallet fail the check.
    function test_buyerCantFailTheirOwnCheck() public {
        bytes32 id = open(terms("atk", OrvynMarket.Kind.Goods, 100e18, 200, 1, address(0)));
        vm.prank(seller);
        m.deliver(id, 0);
        vm.prank(buyer);
        m.nameAttestor(id, 0, stranger);
        vm.prank(stranger);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.attest(id, 0, false, 0);
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.refund(id);
        // agreed to one person, swapped for another: not agreed any more
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(OrvynMarket.Bad.selector, "attestor"));
        m.agreeAttestor(id, 0, inspector);
        vm.prank(buyer);
        m.nameAttestor(id, 0, inspector);
        vm.prank(seller);
        m.agreeAttestor(id, 0, inspector);
        vm.prank(buyer);
        m.nameAttestor(id, 0, stranger);
        vm.prank(stranger);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.attest(id, 0, false, 0);
        // and the seller isn't stuck with a buyer who won't name anyone fair
        vm.prank(seller);
        m.dispute(id);
        vm.prank(owner);
        m.resolve(id, 10_000);
        assertEq(usdt.balanceOf(seller), 98e18);
    }

    function test_sellerHasAWayOutWhenTheBuyerIgnoresAFailedCheck() public {
        bytes32 id = house();
        vm.prank(lawyer);
        m.attest(id, 0, false, 0);
        vm.warp(T0 + 3 days);
        vm.prank(seller);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.dispute(id);
        vm.warp(T0 + 3 days + 1);
        vm.prank(seller);
        m.dispute(id);
        assertEq(uint8(status(id)), uint8(OrvynMarket.Status.Disputed));
    }

    // ---------- work and goods ----------

    function test_workReleasesAfterTheReviewWindow() public {
        bytes32 id = work(address(0));
        vm.prank(seller);
        m.deliver(id, 0);
        vm.expectRevert(OrvynMarket.TooEarly.selector);
        m.release(id);
        vm.warp(T0 + 3 days + 1);
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.TooLate.selector);
        m.dispute(id);
        m.release(id);
        assertEq(usdt.balanceOf(seller), 90e18);
    }

    function test_uncheckedGoodsDontRelease_lateCheckRestartsReview() public {
        bytes32 id = open(terms("goods", OrvynMarket.Kind.Goods, 100e18, 200, 1, address(0)));
        vm.prank(buyer);
        m.nameAttestor(id, 0, inspector);
        vm.prank(seller);
        m.agreeAttestor(id, 0, inspector);
        vm.prank(seller);
        m.deliver(id, 0);
        vm.warp(T0 + 10 days);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.release(id);
        vm.prank(inspector);
        m.attest(id, 0, true, 0);
        vm.expectRevert(OrvynMarket.TooEarly.selector);
        m.release(id);
        vm.warp(T0 + 13 days + 1);
        m.release(id);
        assertEq(usdt.balanceOf(seller), 98e18);
    }

    function test_buyerCancelsBeforeAcceptance() public {
        OrvynMarket.Terms memory t = terms("c", OrvynMarket.Kind.Work, 100e18, 1_000, 0, address(0));
        bytes memory q = sign(t);
        vm.prank(buyer);
        m.fund(t, q);
        vm.prank(buyer);
        m.refund("c");
        assertEq(usdt.balanceOf(buyer), 1_000_000e18);
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.WrongStatus.selector);
        m.fund(t, q);
    }

    function test_buyerCantPullOutOnceAccepted() public {
        bytes32 id = work(address(0));
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.refund(id);
        vm.warp(T0 + 60 days + 1);
        vm.prank(seller);
        vm.expectRevert(OrvynMarket.TooLate.selector);
        m.deliver(id, 0);
        vm.prank(buyer);
        m.refund(id);
        assertEq(usdt.balanceOf(buyer), 1_000_000e18);
    }

    // ---------- disputes ----------

    function test_verifierRulesAndNobodyAppeals() public {
        bytes32 id = work(verifier);
        vm.prank(buyer);
        m.dispute(id);
        vm.prank(stranger);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.rule(id, 0);
        vm.prank(verifier);
        m.rule(id, 4_000);
        vm.expectRevert(OrvynMarket.TooEarly.selector);
        m.execute(id);
        vm.warp(T0 + 3 days + 1);
        m.execute(id);
        assertEq(usdt.balanceOf(seller), 36e18, "40 less 10%");
        assertEq(m.getDeal(id).toBuyer, 60e18);
    }

    function test_appealGoesToOrvyn() public {
        bytes32 id = work(verifier);
        vm.prank(buyer);
        m.dispute(id);
        vm.prank(verifier);
        m.rule(id, 10_000);
        vm.prank(buyer);
        m.appeal(id);
        vm.prank(owner);
        m.resolve(id, 0);
        assertEq(usdt.balanceOf(buyer), 1_000_000e18);
    }

    function test_silentVerifierThenSilentOwnerNeverStrandsMoney() public {
        bytes32 id = work(verifier);
        vm.prank(buyer);
        m.dispute(id);
        vm.prank(seller);
        vm.expectRevert(OrvynMarket.TooEarly.selector);
        m.appeal(id);
        vm.warp(T0 + 7 days + 1);
        vm.prank(verifier);
        vm.expectRevert(OrvynMarket.TooLate.selector);
        m.rule(id, 0);
        vm.prank(seller);
        m.appeal(id);
        vm.warp(block.timestamp + 60 days + 1);
        m.execute(id);
        assertEq(usdt.balanceOf(buyer), 1_000_000e18);
    }

    function test_ownerCantTouchAnUndisputedDeal() public {
        bytes32 id = work(address(0));
        vm.startPrank(owner);
        vm.expectRevert(OrvynMarket.WrongStatus.selector);
        m.resolve(id, 0);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.refund(id);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.approve(id);
        m.withdrawFees(address(usdt), owner);
        vm.stopPrank();
        assertEq(usdt.balanceOf(owner), 0);
    }

    // ---------- quotes ----------

    function test_termsCantBeChangedAfterTheQuote() public {
        OrvynMarket.Terms memory t = terms("q", OrvynMarket.Kind.Work, 100e18, 1_000, 0, address(0));
        bytes memory q = sign(t);
        t.kind = OrvynMarket.Kind.Asset;
        t.feeBps = 50;
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(OrvynMarket.Bad.selector, "quote"));
        m.fund(t, q);
    }

    function test_quoteIsForThatBuyerAndExpires() public {
        OrvynMarket.Terms memory t = terms("q", OrvynMarket.Kind.Work, 100e18, 1_000, 0, address(0));
        bytes memory q = sign(t);
        vm.prank(stranger);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.fund(t, q);
        vm.warp(T0 + 2 hours);
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.TooLate.selector);
        m.fund(t, q);
    }

    function test_feeOnTransferTokensRefused() public {
        FeeOnTransferERC20 f = new FeeOnTransferERC20();
        vm.prank(owner);
        m.setToken(address(f), true);
        f.mint(buyer, 100e18);
        OrvynMarket.Terms memory t = terms("f", OrvynMarket.Kind.Goods, 100e18, 200, 0, address(0));
        t.token = address(f);
        bytes memory q = sign(t);
        vm.startPrank(buyer);
        f.approve(address(m), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(OrvynMarket.Bad.selector, "payment"));
        m.fund(t, q);
        vm.stopPrank();
    }

    function test_pauseStopsNewDealsNotOpenOnes() public {
        bytes32 id = work(address(0));
        vm.prank(owner);
        m.setPaused(true);
        OrvynMarket.Terms memory t = terms("p", OrvynMarket.Kind.Work, 100e18, 1_000, 0, address(0));
        bytes memory q = sign(t);
        vm.prank(buyer);
        vm.expectRevert(OrvynMarket.NotAllowed.selector);
        m.fund(t, q);
        vm.prank(buyer);
        m.approve(id);
        assertEq(uint8(status(id)), uint8(OrvynMarket.Status.Closed));
    }

    /// The API signs quotes from its own encoding (crates/core/src/market.rs); both must agree.
    function test_quoteHashMatchesTheServer() public {
        vm.chainId(56);
        OrvynMarket.Terms memory t = OrvynMarket.Terms(keccak256("d1"), address(1), address(2), address(3), address(4), 5, OrvynMarket.Kind.Asset, 50, 2, 6, 7, keccak256("text"), 8);
        address[] memory none = new address[](0);
        deployCodeTo("OrvynMarket.sol:OrvynMarket", abi.encode(owner, owner, none), address(0x1111));
        bytes32 h = OrvynMarket(address(0x1111)).quoteHash(t);
        assertEq(vm.toString(h), vm.trim(vm.readFile("test/fixtures/market-quote.txt")));
    }

    // ---------- money always adds up ----------

    function testFuzz_everySplitAddsUp(uint96 amount, uint16 fee, uint16 split) public {
        amount = uint96(bound(amount, 1, 1_000_000e18));
        fee = uint16(bound(fee, 0, 1_000));
        split = uint16(bound(split, 0, 10_000));
        bytes32 id = open(terms("z", OrvynMarket.Kind.Work, amount, fee, 0, address(0)));
        vm.prank(buyer);
        m.dispute(id);
        vm.prank(owner);
        m.resolve(id, split);
        OrvynMarket.Deal memory d = m.getDeal(id);
        assertEq(d.toSeller + d.toBuyer + m.fees(address(usdt)), amount);
        assertEq(usdt.balanceOf(address(m)), m.fees(address(usdt)));
    }
}
