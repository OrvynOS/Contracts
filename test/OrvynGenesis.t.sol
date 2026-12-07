// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockAgentId, MockERC20} from "./Mocks.sol";
import {AgentIdGate} from "../src/launch/AgentIdGate.sol";
import {OrvynGenesis} from "../src/launch/OrvynGenesis.sol";

contract MockPoints {
    mapping(address => uint256) public balanceOf;

    function set(address w, uint256 n) external {
        balanceOf[w] = n;
    }
}

contract OrvynGenesisTest is Test {
    MockAgentId ids;
    MockPoints pts;
    MockERC20 orvyn;
    OrvynGenesis g;
    address owner = address(0x0A11);
    address treasury = address(0x7EA5);
    address alice = address(0xA11CE);
    address bob = address(0xB0B0);

    function setUp() public {
        ids = new MockAgentId();
        pts = new MockPoints();
        orvyn = new MockERC20("ORVYN");
        g = new OrvynGenesis(address(ids), address(pts), treasury, owner, "https://app.orvyn.cash/genesis/", 500);
        for (uint256 i; i < 2; ++i) {
            address w = i == 0 ? alice : bob;
            ids.set(w, true);
            pts.set(w, 1000);
            orvyn.mint(w, 100_000_000e18);
            vm.prank(w);
            orvyn.approve(address(g), type(uint256).max);
        }
    }


    function test_closedUntilOrvynIsSet() public {
        vm.prank(alice);
        vm.expectRevert(OrvynGenesis.NotOpen.selector);
        g.mint(1, type(uint256).max);
        vm.prank(alice);
        vm.expectRevert();
        g.setOrvyn(address(orvyn));
        vm.prank(owner);
        g.setOrvyn(address(orvyn));
        vm.prank(owner);
        vm.expectRevert(OrvynGenesis.AlreadySet.selector);
        g.setOrvyn(address(1));
    }

    function test_mintRules() public {
        vm.prank(owner);
        g.setOrvyn(address(orvyn));
        assertEq(g.priceOf(1), 11e18);
        assertEq(g.priceOf(2), 55e18);
        assertEq(g.priceOf(1111), 48_851e18);
        assertEq(g.costOf(2), 66e18);
        // gates: an Agent ID and 1,000 points
        address nobody = address(0x0BAD);
        vm.prank(nobody);
        vm.expectRevert(AgentIdGate.NoAgentId.selector);
        g.mint(1, type(uint256).max);
        pts.set(bob, 999);
        vm.prank(bob);
        vm.expectRevert(OrvynGenesis.NotEnoughPoints.selector);
        g.mint(1, type(uint256).max);
        pts.set(bob, 1000);
        // a price that rose first can't take more than agreed
        vm.prank(alice);
        g.mint(2, 66e18);
        vm.prank(bob);
        vm.expectRevert(OrvynGenesis.TooExpensive.selector);
        g.mint(1, 11e18);
        vm.prank(bob);
        g.mint(1, 99e18);
        assertEq(orvyn.balanceOf(treasury), 165e18, "11 + 55 + 99 to the treasury");
        assertEq(g.ownerOf(3), bob);
        assertEq(g.tokenURI(3), "https://app.orvyn.cash/genesis/3");
        (address r, uint256 a) = g.royaltyInfo(3, 100e18);
        assertEq(r, treasury);
        assertEq(a, 5e18);
    }

    function test_soldOutAt1111() public {
        vm.prank(owner);
        g.setOrvyn(address(orvyn));
        uint256 total = g.costOf(1111);
        assertEq(total, 1111 * 11e18 + 44e18 * (1111 * 1110 / 2), "27,142,841 ORVYN for all of them");
        orvyn.mint(alice, total);
        vm.prank(alice);
        g.mint(1111, total);
        vm.prank(bob);
        vm.expectRevert(OrvynGenesis.SoldOut.selector);
        g.mint(1, type(uint256).max);
        assertEq(g.totalSupply(), 1111);
    }
}
