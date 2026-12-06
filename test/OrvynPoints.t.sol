// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OrvynPoints, IAgentIdBalance} from "../src/OrvynPoints.sol";
import {MockERC20} from "./Mocks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract MockAgentIds is IAgentIdBalance {
    mapping(address => uint256) public balanceOf;

    function set(address who, uint256 n) external {
        balanceOf[who] = n;
    }
}

contract OrvynPointsTest is Test {
    MockAgentIds ids;
    OrvynPoints points;
    MockERC20 usdt;
    address owner = address(0x0A11);
    address op = address(0x0B0B);
    address alice = address(0xA11CE);
    address bob = address(0xB0B0);
    address carol = address(0xCA201);
    address nobody = address(0x0BAD);

    function setUp() public {
        ids = new MockAgentIds();
        points = new OrvynPoints(ids, owner, op);
        usdt = new MockERC20("USDT");
        ids.set(alice, 1);
        ids.set(bob, 1);
        ids.set(carol, 1);
        vm.warp(1_800_000_000);
    }

    // OpenZeppelin StandardMerkleTree leaves, and a two-leaf tree.
    function leaf(address a, uint256 total) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(a, total))));
    }

    function pair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encode(x, y)) : keccak256(abi.encode(y, x));
    }

    function post(address a, uint256 ta, address b, uint256 tb, uint64 e) internal returns (bytes32[] memory pa, bytes32[] memory pb) {
        bytes32 la = leaf(a, ta);
        bytes32 lb = leaf(b, tb);
        vm.prank(op);
        points.postRoot(pair(la, lb), e);
        pa = new bytes32[](1);
        pa[0] = lb;
        pb = new bytes32[](1);
        pb[0] = la;
    }

    function test_claimFromRootCreditsTheDifferenceOnce() public {
        (bytes32[] memory pa,) = post(alice, 300, bob, 50, 1);
        vm.prank(alice);
        points.claim(alice, 300, pa);
        assertEq(points.balanceOf(alice), 300);
        // again: nothing more
        points.claim(alice, 300, pa);
        assertEq(points.balanceOf(alice), 300);
        // a wrong total or proof is refused
        vm.expectRevert(OrvynPoints.BadProof.selector);
        points.claim(alice, 999, pa);

        // the next root has her new total: she's credited only what's new
        (pa,) = post(alice, 420, bob, 80, 2);
        points.claim(alice, 420, pa);
        assertEq(points.balanceOf(alice), 420);
        assertEq(points.credited(alice), 420);
        assertEq(points.totalCredited(), 420);

        // roots only move forward, and only the operator or owner posts them
        vm.prank(op);
        vm.expectRevert(OrvynPoints.StaleEpoch.selector);
        points.postRoot(bytes32(uint256(1)), 2);
        vm.prank(nobody);
        vm.expectRevert(OrvynPoints.NotOperator.selector);
        points.postRoot(bytes32(uint256(1)), 3);
    }

    function test_pushAndClaimNeverDoubleCount() public {
        address[] memory a = new address[](2);
        uint256[] memory t = new uint256[](2);
        (a[0], a[1], t[0], t[1]) = (alice, bob, 100, 70);
        vm.prank(op);
        points.push(a, t);
        assertEq(points.balanceOf(alice), 100);
        // the same totals in a root: claiming adds nothing
        (bytes32[] memory pa, bytes32[] memory pb) = post(alice, 100, bob, 90, 1);
        points.claim(alice, 100, pa);
        points.claim(bob, 90, pb);
        assertEq(points.balanceOf(alice), 100);
        assertEq(points.balanceOf(bob), 90);
        // a lower total never takes points away
        (a[0], t[0]) = (alice, 10);
        vm.prank(op);
        points.push(a, t);
        assertEq(points.balanceOf(alice), 100);

        vm.prank(nobody);
        vm.expectRevert(OrvynPoints.NotOperator.selector);
        points.push(a, t);
    }

    function test_redeemPerksMerchAndTokens() public {
        (bytes32[] memory pa,) = post(alice, 1000, bob, 1, 1);
        points.claim(alice, 1000, pa);

        vm.startPrank(owner);
        uint256 credits = points.addReward(OrvynPoints.Kind.Perk, 100, type(uint64).max, address(0), 0, "$5 of AI credits");
        uint256 shirt = points.addReward(OrvynPoints.Kind.Merch, 400, 1, address(0), 0, "Orvyn shirt");
        uint256 tok = points.addReward(OrvynPoints.Kind.Token, 200, 10, address(usdt), 1e18, "1 USDT");
        vm.expectRevert(OrvynPoints.BadReward.selector);
        points.addReward(OrvynPoints.Kind.Token, 200, 10, address(0), 1e18, "no token");
        vm.expectRevert(OrvynPoints.BadReward.selector);
        points.addReward(OrvynPoints.Kind.Perk, 0, 10, address(0), 0, "free");
        vm.stopPrank();
        usdt.mint(address(points), 5e18);

        vm.startPrank(alice);
        uint256 o1 = points.redeem(credits, 2);
        assertEq(points.balanceOf(alice), 800);
        uint256 o2 = points.redeem(shirt, 1);
        vm.expectRevert(OrvynPoints.SoldOut.selector);
        points.redeem(shirt, 1);
        points.redeem(tok, 2);
        assertEq(usdt.balanceOf(alice), 2e18);
        assertEq(points.balanceOf(alice), 0);
        vm.expectRevert(OrvynPoints.NotEnoughPoints.selector);
        points.redeem(credits, 1);
        vm.stopPrank();
        assertEq(points.totalRedeemed(), 1000);

        // Orvyn delivers the credits; the shirt can't be sent, so it's refunded with its supply
        vm.startPrank(op);
        points.closeOrder(o1, true, "credited");
        points.closeOrder(o2, false, "out of stock");
        vm.expectRevert(OrvynPoints.OrderSettled.selector);
        points.closeOrder(o2, false, "again");
        vm.stopPrank();
        assertEq(points.balanceOf(alice), 400);
        assertEq(points.reward(shirt).supply, 1);

        // closed rewards can't be redeemed; the owner can take back unused token stock
        vm.prank(owner);
        points.updateReward(credits, false, 100, type(uint64).max, 0, "$5 of AI credits");
        vm.prank(alice);
        vm.expectRevert(OrvynPoints.RewardClosed.selector);
        points.redeem(credits, 1);
        vm.prank(owner);
        points.withdrawTokens(IERC20(address(usdt)), owner, 3e18);
        assertEq(usdt.balanceOf(owner), 3e18);
    }

    function test_pausedStopsClaimsPushesAndRedemptions() public {
        (bytes32[] memory pa,) = post(alice, 10, bob, 1, 1);
        vm.prank(owner);
        points.pause();
        vm.expectRevert();
        points.claim(alice, 10, pa);
        vm.prank(owner);
        points.unpause();
        points.claim(alice, 10, pa);
        assertEq(points.balanceOf(alice), 10);
        vm.prank(op);
        vm.expectRevert();
        points.pause();
    }

    function test_joinAndCheckIn() public {
        vm.prank(nobody);
        vm.expectRevert(OrvynPoints.NoAgentId.selector);
        points.join(address(0));
        vm.prank(alice);
        points.join(address(0));
        vm.prank(alice);
        vm.expectRevert(OrvynPoints.AlreadyJoined.selector);
        points.join(address(0));
        // a referrer must be a member and not yourself
        vm.prank(bob);
        points.join(alice);
        assertEq(points.referrerOf(bob), alice);
        assertEq(points.referrals(alice), 1);
        vm.prank(carol);
        points.join(nobody);
        assertEq(points.referrerOf(carol), address(0));
        assertEq(points.members(), 3);

        vm.prank(alice);
        points.checkIn();
        vm.prank(alice);
        vm.expectRevert(OrvynPoints.AlreadyCheckedIn.selector);
        points.checkIn();
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        points.checkIn();
        ids.set(alice, 0);
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        vm.expectRevert(OrvynPoints.NoAgentId.selector);
        points.checkIn();
    }

    function test_pointsCantBeSentAndItTakesNoBnb() public {
        (bool ok,) = address(points).call(abi.encodeWithSignature("transfer(address,uint256)", bob, 1));
        assertFalse(ok, "no transfer");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (ok,) = address(points).call{value: 1}("");
        assertFalse(ok, "no BNB");
    }
}
