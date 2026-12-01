// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OrvynStaking} from "../src/OrvynStaking.sol";
import {MockERC20, FeeOnTransferERC20} from "./Mocks.sol";

contract OrvynStakingTest is Test {
    OrvynStaking s;
    MockERC20 orvyn;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 constant T0 = 1_700_000_000;

    function setUp() public {
        vm.warp(T0);
        orvyn = new MockERC20("ORVYN");
        s = new OrvynStaking(orvyn);
        address[2] memory people = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            orvyn.mint(people[i], 1_000_000_000e18);
            vm.prank(people[i]);
            orvyn.approve(address(s), type(uint256).max);
        }
    }

    function stake(address who, uint256 n) internal {
        vm.prank(who);
        s.stake(n);
    }

    function test_publishedRates() public view {
        assertEq(s.perDay(10_000e18), 10e18);
        assertEq(s.perDay(1_000_000e18), 100e18);
        assertEq(s.perDay(1_000_000_000e18) / 1e18, 3162, "the whole supply");
        assertGt(s.perDay(1_000e18), 3e18);
        assertEq(s.perDay(1_000e18 - 1), 0);
        assertEq(s.perDay(0), 0);
    }

    function test_earnsByTimeAndKeepsItAfterUnstaking() public {
        stake(alice, 10_000e18);
        assertEq(s.earnedOf(alice), 0, "nothing for a stake held for no time");
        vm.warp(T0 + 3 days);
        assertEq(s.earnedOf(alice), 30e18);
        vm.prank(alice);
        s.unstake(10_000e18);
        assertEq(orvyn.balanceOf(alice), 1_000_000_000e18, "the stake comes back in full");
        vm.warp(T0 + 30 days);
        assertEq(s.earnedOf(alice), 30e18, "kept, and no more");
    }

    function test_changingAStakeNeverRewritesThePast() public {
        stake(alice, 10_000e18);
        vm.warp(T0 + 10 days);
        stake(alice, 990_000e18);
        assertEq(s.earnedOf(alice), 100e18);
        vm.warp(T0 + 11 days);
        assertEq(s.earnedOf(alice), 200e18);
        vm.prank(alice);
        s.unstake(999_500e18);
        vm.warp(T0 + 50 days);
        assertEq(s.earnedOf(alice), 200e18, "below the minimum earns nothing");
    }

    function test_stakeAndUnstakeInOneBlockEarnsNothing() public {
        stake(alice, 1_000_000_000e18);
        vm.prank(alice);
        s.unstake(1_000_000_000e18);
        vm.warp(T0 + 1 days);
        assertEq(s.earnedOf(alice), 0);
    }

    function test_nobodyTakesAnothersStake() public {
        stake(alice, 5_000e18);
        stake(bob, 2_000e18);
        vm.prank(bob);
        vm.expectRevert(OrvynStaking.NotThatMuch.selector);
        s.unstake(2_000e18 + 1);
        vm.prank(bob);
        vm.expectRevert(OrvynStaking.NotThatMuch.selector);
        s.unstake(0);
        vm.prank(alice);
        vm.expectRevert(OrvynStaking.NothingToStake.selector);
        s.stake(0);
        assertEq(s.totalStaked(), 7_000e18);
    }

    /// Tokens that tax transfers: only what arrived counts, so everyone can always be paid back.
    function test_onlyWhatArrivesCounts() public {
        FeeOnTransferERC20 f = new FeeOnTransferERC20();
        OrvynStaking t = new OrvynStaking(IERC20(address(f)));
        f.mint(alice, 10_000e18);
        vm.startPrank(alice);
        f.approve(address(t), type(uint256).max);
        t.stake(10_000e18);
        (uint256 amount,,) = t.stakeOf(alice);
        assertEq(amount, 9_900e18);
        t.unstake(9_900e18);
        vm.stopPrank();
        assertEq(f.balanceOf(address(t)), 0);
    }

    function testFuzz_neverFallsAndAlwaysPaysBack(uint96 a, uint96 b, uint32 t1, uint32 t2) public {
        uint256 x = bound(a, 1, 400_000_000e18);
        uint256 y = bound(b, 1, 400_000_000e18);
        stake(alice, x);
        stake(bob, y);
        vm.warp(T0 + t1);
        uint256 e1 = s.earnedOf(alice);
        stake(alice, y);
        assertEq(s.earnedOf(alice), e1);
        vm.warp(block.timestamp + t2);
        assertGe(s.earnedOf(alice), e1);
        vm.prank(alice);
        s.unstake(x + y);
        vm.prank(bob);
        s.unstake(y);
        assertEq(orvyn.balanceOf(address(s)), 0);
        assertEq(s.totalStaked(), 0);
    }
}
