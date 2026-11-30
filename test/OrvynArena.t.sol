// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {OrvynArena} from "../src/OrvynArena.sol";
import {MockERC20, FeeOnTransferERC20} from "./Mocks.sol";

contract OrvynArenaTest is Test {
    OrvynArena c;
    MockERC20 usdt;

    address owner = makeAddr("owner");
    uint256 opKey = 0xA11CE;
    address op;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address stranger = makeAddr("stranger");

    uint256 constant ONE = 1e18;
    uint64 constant T0 = 1_700_000_000;
    string constant ID = "m_kizuna_1";

    function setUp() public {
        vm.warp(T0);
        op = vm.addr(opKey);
        usdt = new MockERC20("USDT");
        c = OrvynArena(address(new ERC1967Proxy(address(new OrvynArena()), abi.encodeCall(OrvynArena.initialize, (owner, 500)))));
        vm.startPrank(owner);
        c.setToken(address(usdt), ONE, 1_000 * ONE);
        c.addOperator(op);
        vm.stopPrank();
        for (uint256 i; i < 3; ++i) {
            address p = [alice, bob, carol][i];
            usdt.mint(p, 100 * ONE);
            vm.prank(p);
            usdt.approve(address(c), type(uint256).max);
        }
    }

    function ticket(uint256 key, string memory id, address player, uint256 stake, uint8 seats, uint64 joinBy) internal view returns (bytes memory) {
        bytes32 h = MessageHashUtils.toEthSignedMessageHash(c.ticketHash(id, player, address(usdt), stake, seats, joinBy));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, h);
        return abi.encodePacked(r, s, v);
    }

    function joinAs(address p, uint256 stake, uint8 seats) internal {
        joinExpecting(p, stake, seats, bytes4(0));
    }

    /// Join, expecting `err` (0: success). The ticket is signed first so the revert check is on join.
    function joinExpecting(address p, uint256 stake, uint8 seats, bytes4 err) internal {
        uint64 joinBy = T0 + 600;
        bytes memory t = ticket(opKey, ID, p, stake, seats, joinBy);
        vm.prank(p);
        if (err != bytes4(0)) vm.expectRevert(err);
        c.join(ID, address(usdt), stake, seats, joinBy, t);
    }

    function test_headToHeadPaysWinnerMinusFivePercent() public {
        joinAs(alice, 10 * ONE, 2);
        assertEq(uint8(c.getMatch(ID).status), uint8(OrvynArena.Status.Open));
        joinAs(bob, 10 * ONE, 2);
        assertEq(uint8(c.getMatch(ID).status), uint8(OrvynArena.Status.Live));
        assertEq(c.held(address(usdt)), 20 * ONE);

        vm.prank(op);
        c.settle(ID, bob);
        assertEq(usdt.balanceOf(bob), 90 * ONE + 19 * ONE);
        assertEq(usdt.balanceOf(alice), 90 * ONE);
        assertEq(c.fees(address(usdt)), 1 * ONE);
        assertEq(c.held(address(usdt)), 0);

        vm.prank(owner);
        c.withdrawFees(address(usdt), ONE, owner);
        assertEq(usdt.balanceOf(owner), ONE);
    }

    function test_threeWayRace() public {
        joinAs(alice, 5 * ONE, 3);
        joinAs(bob, 5 * ONE, 3);
        joinAs(carol, 5 * ONE, 3);
        vm.prank(op);
        c.settle(ID, carol);
        // pot 15, fee 0.75
        assertEq(usdt.balanceOf(carol), 95 * ONE + 14.25e18);
    }

    function test_ticketsAreForOnePlayerAndOneMatch() public {
        uint64 joinBy = T0 + 600;
        bytes memory forAlice = ticket(opKey, ID, alice, 10 * ONE, 2, joinBy);
        // bob can't use alice's ticket
        vm.prank(bob);
        vm.expectRevert(OrvynArena.BadTicket.selector);
        c.join(ID, address(usdt), 10 * ONE, 2, joinBy, forAlice);
        // nor a different stake
        vm.prank(alice);
        vm.expectRevert(OrvynArena.BadTicket.selector);
        c.join(ID, address(usdt), 11 * ONE, 2, joinBy, forAlice);
        // tickets signed by anyone but the operator are refused
        bytes memory forged = ticket(0xB0B, ID, alice, 10 * ONE, 2, joinBy);
        vm.prank(alice);
        vm.expectRevert(OrvynArena.BadTicket.selector);
        c.join(ID, address(usdt), 10 * ONE, 2, joinBy, forged);
    }

    function test_noSeatTwiceNoFourthSeat() public {
        joinAs(alice, 10 * ONE, 2);
        joinExpecting(alice, 10 * ONE, 2, OrvynArena.AlreadySeated.selector);
        joinAs(bob, 10 * ONE, 2);
        joinExpecting(carol, 10 * ONE, 2, OrvynArena.WrongStatus.selector);
    }

    function test_onlyOperatorSettlesAndOnlyToAPlayer() public {
        joinAs(alice, 10 * ONE, 2);
        joinAs(bob, 10 * ONE, 2);
        vm.prank(stranger);
        vm.expectRevert(OrvynArena.NotOperator.selector);
        c.settle(ID, alice);
        vm.prank(op);
        vm.expectRevert(OrvynArena.NotAPlayer.selector);
        c.settle(ID, stranger);
        vm.prank(op);
        c.settle(ID, alice);
        vm.prank(op);
        vm.expectRevert(OrvynArena.WrongStatus.selector);
        c.settle(ID, alice);
    }

    function test_refundReturnsEveryStakeInFull() public {
        joinAs(alice, 10 * ONE, 2);
        joinAs(bob, 10 * ONE, 2);
        vm.prank(op);
        c.refund(ID, "draw");
        assertEq(usdt.balanceOf(alice), 100 * ONE);
        assertEq(usdt.balanceOf(bob), 100 * ONE);
        assertEq(c.fees(address(usdt)), 0);
    }

    function test_unfilledMatchExpires() public {
        joinAs(alice, 10 * ONE, 2);
        vm.expectRevert(OrvynArena.TooEarly.selector);
        c.expire(ID);
        vm.warp(T0 + 601);
        joinExpecting(bob, 10 * ONE, 2, OrvynArena.JoinClosed.selector);
        vm.prank(stranger);
        c.expire(ID);
        assertEq(usdt.balanceOf(alice), 100 * ONE);
    }

    function test_unsettledMatchCanBeReclaimed() public {
        joinAs(alice, 10 * ONE, 2);
        joinAs(bob, 10 * ONE, 2);
        vm.warp(T0 + 600 + 2 days);
        vm.expectRevert(OrvynArena.TooEarly.selector);
        c.reclaim(ID);
        vm.warp(T0 + 600 + 2 days + 1);
        vm.prank(stranger);
        c.reclaim(ID);
        assertEq(usdt.balanceOf(alice), 100 * ONE);
        assertEq(usdt.balanceOf(bob), 100 * ONE);
    }

    function test_stakeLimitsAndTokens() public {
        uint64 joinBy = T0 + 600;
        bytes memory t = ticket(opKey, ID, alice, ONE / 2, 2, joinBy);
        vm.prank(alice);
        vm.expectRevert(OrvynArena.StakeOutOfRange.selector);
        c.join(ID, address(usdt), ONE / 2, 2, joinBy, t);

        FeeOnTransferERC20 fot = new FeeOnTransferERC20();
        vm.prank(owner);
        c.setToken(address(fot), 1, type(uint256).max);
        fot.mint(alice, 100 * ONE);
        vm.prank(alice);
        fot.approve(address(c), type(uint256).max);
        bytes32 h = MessageHashUtils.toEthSignedMessageHash(c.ticketHash(ID, alice, address(fot), ONE, 2, joinBy));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(opKey, h);
        vm.prank(alice);
        vm.expectRevert(OrvynArena.ReceivedLess.selector);
        c.join(ID, address(fot), ONE, 2, joinBy, abi.encodePacked(r, s, v));
    }

    function test_feeIsSnapshottedAndCapped() public {
        joinAs(alice, 10 * ONE, 2);
        vm.prank(owner);
        c.setFeeBps(1_000);
        joinAs(bob, 10 * ONE, 2);
        vm.prank(op);
        c.settle(ID, alice);
        assertEq(c.fees(address(usdt)), ONE, "still 5%");
        vm.prank(owner);
        vm.expectRevert(OrvynArena.FeeTooHigh.selector);
        c.setFeeBps(1_001);
    }

    /// The API signs tickets from its own encoding (crates/core/src/arena/stakes.rs); both must agree.
    function test_ticketHashMatchesTheServer() public {
        vm.chainId(56);
        assertEq(
            c.ticketHash("k_test", alice, address(usdt), 10e18, 2, 1_700_000_600),
            keccak256(abi.encode("OrvynArena.join", uint256(56), address(c), keccak256(bytes("k_test")), alice, address(usdt), uint256(10e18), uint8(2), uint64(1_700_000_600)))
        );
        // the fixed vector the server's test checks
        bytes32 v = keccak256(
            abi.encode("OrvynArena.join", uint256(56), address(0xa4e4a), keccak256(bytes("k_test")), address(0xa11ce), 0x55d398326f99059fF775485246999027B3197955, uint256(10e18), uint8(2), uint64(1_700_000_600))
        );
        emit log_bytes32(v);
    }

    function test_feesCantTouchStakes() public {
        joinAs(alice, 10 * ONE, 2);
        vm.prank(owner);
        vm.expectRevert(OrvynArena.ExceedsCollected.selector);
        c.withdrawFees(address(usdt), ONE, owner);
    }
}
