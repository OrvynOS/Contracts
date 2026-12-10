// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Orvyn} from "../src/token/Orvyn.sol";

interface IRouter {
    function addLiquidityETH(address token, uint256 amountTokenDesired, uint256 amountTokenMin, uint256 amountETHMin, address to, uint256 deadline)
        external
        payable
        returns (uint256, uint256, uint256);
    function swapExactETHForTokensSupportingFeeOnTransferTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external payable;
    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external;
}

interface IFactory {
    function getPair(address, address) external view returns (address);
}

/// The Orvyn token against the real PancakeSwap V2 on a BNB Chain fork
/// (FORK_BSC=1 forge test --match-path test/Orvyn.fork.t.sol).
contract OrvynForkTest is Test {
    IRouter constant ROUTER = IRouter(0x10ED43C718714eb63d5aA57B78B54704E256024E);
    address constant FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address owner = makeAddr("owner");
    address marketing = makeAddr("marketing");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    Orvyn t;
    uint256 constant SUPPLY = 1_000_000_000 ether;

    function setUp() public {
        if (!vm.envOr("FORK_BSC", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envOr("BSC_FORK_URL", string("https://bsc-rpc.publicnode.com")));
        t = new Orvyn(owner, address(ROUTER), marketing, SUPPLY / 100, SUPPLY / 200); // 1% wallet, 0.5% transfer
    }

    function _addLiquidity() internal {
        vm.deal(owner, 100 ether);
        vm.startPrank(owner);
        t.approve(address(ROUTER), type(uint256).max);
        ROUTER.addLiquidityETH{value: 50 ether}(address(t), SUPPLY / 2, 0, 0, owner, block.timestamp);
        vm.stopPrank();
    }

    function _buy(address who, uint256 bnb) internal {
        vm.deal(who, who.balance + bnb);
        address[] memory path = new address[](2);
        path[0] = WBNB;
        path[1] = address(t);
        vm.prank(who);
        ROUTER.swapExactETHForTokensSupportingFeeOnTransferTokens{value: bnb}(0, path, who, block.timestamp);
    }

    function _sell(address who, uint256 amount) internal {
        address[] memory path = new address[](2);
        path[0] = address(t);
        path[1] = WBNB;
        vm.startPrank(who);
        t.approve(address(ROUTER), amount);
        ROUTER.swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, who, block.timestamp);
        vm.stopPrank();
    }

    function test_deploys_supply_pair_and_no_liquidity() public view {
        assertEq(t.totalSupply(), SUPPLY);
        assertEq(t.balanceOf(owner), SUPPLY);
        assertEq(t.pair(), IFactory(FACTORY).getPair(address(t), WBNB));
        assertTrue(t.pair() != address(0));
        assertEq(t.balanceOf(t.pair()), 0);
        assertEq(address(t.router()), address(ROUTER));
        assertEq(t.wbnb(), WBNB);
        assertEq(t.DEAD(), DEAD);
        assertEq(t.TAX_BPS(), 200);
        assertEq(t.name(), "Orvyn");
        assertEq(t.symbol(), "ORVYN");
    }

    function test_wallet_transfers_are_not_taxed() public {
        vm.prank(owner);
        t.transfer(alice, 1_000_000 ether);
        vm.prank(alice);
        t.transfer(bob, 1_000_000 ether);
        assertEq(t.balanceOf(bob), 1_000_000 ether);
        assertEq(t.balanceOf(address(t)), 0);
    }

    function test_buys_pay_two_percent() public {
        _addLiquidity();
        uint256 pairBefore = t.balanceOf(t.pair());
        _buy(alice, 0.1 ether);
        uint256 out = pairBefore - t.balanceOf(t.pair());
        assertEq(t.balanceOf(address(t)), out * 200 / 10_000);
        assertEq(t.balanceOf(alice), out - out * 200 / 10_000);
    }

    function test_sells_pay_two_percent_and_tax_becomes_bnb_for_marketing() public {
        _addLiquidity();
        vm.prank(owner);
        t.setSwapThreshold(1_000 ether);
        _buy(alice, 0.2 ether);
        uint256 taxed = t.balanceOf(address(t));
        assertGt(taxed, 1_000 ether);
        uint256 sell = t.balanceOf(alice) / 2;
        uint256 pairBefore = t.balanceOf(t.pair());
        _sell(alice, sell);
        // the threshold's worth was swapped to BNB for marketing before the sell
        assertGt(marketing.balance, 0);
        // the pair got the sell minus 2%, plus the swapped tax
        assertEq(t.balanceOf(t.pair()) - pairBefore, sell - sell * 200 / 10_000 + 1_000 ether);
        assertEq(t.balanceOf(address(t)), taxed - 1_000 ether + sell * 200 / 10_000);
    }

    function test_sells_never_fail_without_liquidity_to_swap_into() public {
        // a sell can't happen without liquidity, but the tax swap's failure must not revert transfers:
        // fill the contract and have the owner force a swap with an empty pool
        vm.prank(owner);
        t.transfer(address(t), 10_000 ether);
        vm.prank(owner);
        t.swapTaxNow();
        assertEq(t.balanceOf(address(t)), 10_000 ether);
        assertEq(marketing.balance, 0);
    }

    function test_max_transfer_and_max_wallet() public {
        vm.prank(owner);
        t.transfer(alice, SUPPLY / 100);
        vm.prank(alice);
        vm.expectRevert(Orvyn.OverMaxTransfer.selector);
        t.transfer(bob, SUPPLY / 200 + 1);
        vm.prank(alice);
        t.transfer(bob, SUPPLY / 200);
        vm.prank(owner);
        t.transfer(bob, SUPPLY / 200);
        assertEq(t.balanceOf(bob), SUPPLY / 100);
        vm.prank(owner);
        vm.expectRevert(Orvyn.OverMaxWallet.selector);
        t.transfer(bob, 1);
    }

    function test_buys_are_held_to_the_limits() public {
        _addLiquidity();
        // half the pool's BNB buys far more than 0.5% of the supply
        vm.deal(alice, 30 ether);
        address[] memory path = new address[](2);
        path[0] = WBNB;
        path[1] = address(t);
        vm.prank(alice);
        vm.expectRevert(); // the pair's transfer fails: over max transfer
        ROUTER.swapExactETHForTokensSupportingFeeOnTransferTokens{value: 25 ether}(0, path, alice, block.timestamp);
    }

    function test_dead_wallet_is_never_limited() public {
        vm.startPrank(owner);
        t.setLimitExempt(owner, false);
        vm.expectRevert(Orvyn.OverMaxTransfer.selector);
        t.transfer(alice, SUPPLY / 200 + 1);
        t.setLimitExempt(DEAD, false); // ignored
        t.transfer(DEAD, SUPPLY / 200);
        vm.stopPrank();
        assertTrue(t.isLimitExempt(DEAD));
        vm.prank(owner);
        t.setLimits(SUPPLY, SUPPLY);
        vm.prank(owner);
        t.transfer(DEAD, SUPPLY / 10);
        assertEq(t.balanceOf(DEAD), SUPPLY / 200 + SUPPLY / 10);
    }

    function test_owner_updates_limits_never_below_the_floor() public {
        vm.startPrank(owner);
        vm.expectRevert(Orvyn.LimitTooLow.selector);
        t.setLimits(SUPPLY / 1000 - 1, SUPPLY);
        t.setLimits(SUPPLY / 50, SUPPLY / 100);
        vm.stopPrank();
        assertEq(t.maxWallet(), SUPPLY / 50);
        assertEq(t.maxTransfer(), SUPPLY / 100);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        t.setLimits(SUPPLY, SUPPLY);
    }

    function test_no_mint_or_burn() public {
        (bool ok,) = address(t).call(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok);
        (ok,) = address(t).call(abi.encodeWithSignature("burn(uint256)", 1));
        assertFalse(ok);
        vm.prank(owner);
        vm.expectRevert();
        t.transfer(address(0), 1);
    }

    function test_ownership_can_be_renounced_and_trading_carries_on() public {
        _addLiquidity();
        assertTrue(t.isTaxExempt(owner) && t.isLimitExempt(owner));
        vm.startPrank(owner);
        t.setSwapThreshold(1_000 ether);
        t.renounceOwnership();
        vm.stopPrank();
        assertEq(t.owner(), address(0));
        // the old owner keeps nothing: no exemptions, no owner functions
        assertFalse(t.isTaxExempt(owner) || t.isLimitExempt(owner));
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        t.setLimits(SUPPLY, SUPPLY);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        t.setMarketingWallet(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        t.setTaxExempt(owner, true);
        vm.expectRevert(Orvyn.OverMaxTransfer.selector);
        t.transfer(alice, SUPPLY / 200 + 1);
        vm.stopPrank();
        // buys and sells still pay 2%, and the tax still reaches marketing as BNB
        _buy(alice, 0.5 ether);
        _buy(bob, 0.5 ether);
        assertGt(t.balanceOf(address(t)), t.swapThreshold());
        _sell(alice, t.balanceOf(alice) / 2);
        assertGt(marketing.balance, 0);
    }

    function test_exemptions_follow_a_transfer_of_ownership() public {
        vm.prank(owner);
        t.transferOwnership(alice);
        assertFalse(t.isTaxExempt(owner) || t.isLimitExempt(owner));
        assertTrue(t.isTaxExempt(alice) && t.isLimitExempt(alice));
        assertEq(t.owner(), alice);
    }
}
