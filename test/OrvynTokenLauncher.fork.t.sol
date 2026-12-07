// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {MockAgentId, MockERC20} from "./Mocks.sol";
import {AgentIdGate} from "../src/launch/AgentIdGate.sol";
import {OrvynTokenLauncher} from "../src/launch/OrvynTokenLauncher.sol";
import {IPancakeV3Factory} from "../src/launch/IPancake.sol";

interface IV2Router {
    function addLiquidityETH(address token, uint256 amountTokenDesired, uint256 amountTokenMin, uint256 amountETHMin, address to, uint256 deadline)
        external
        payable
        returns (uint256, uint256, uint256);
    function swapExactETHForTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline) external payable returns (uint256[] memory);
}

interface IV2Factory {
    function getPair(address, address) external view returns (address);
}

interface IV3Router {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata) external payable returns (uint256);
}

interface IPoolSlot0 {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint32, bool);
}

/// The launcher against the real PancakeSwap contracts, on a copy of BNB Chain (needs the network:
/// FORK_BSC=1 forge test --match-path test/OrvynTokenLauncher.fork.t.sol).
contract OrvynTokenLauncherForkTest is Test {
    address constant FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address constant NPM = 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address constant WBNB_USDC = 0xf2688Fb5B81049DFB7703aDa5e770543770612C4;
    address constant V2_ROUTER = 0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address constant V2_FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    address constant V3_ROUTER = 0x1b81D678ffb9C0263b24A97847620C99d213eB14;

    MockAgentId ids;
    MockERC20 orvyn;
    OrvynTokenLauncher launcher;
    address pair;
    address owner = address(0x0A11);
    address treasury = address(0x7EA5);
    address alice = address(0xA11CE);
    address agent = address(0xA6E7);
    address trader = address(0x7AD3);
    bool offline;

    function setUp() public {
        if (vm.envOr("FORK_BSC", uint256(0)) == 0) {
            offline = true;
            return;
        }
        vm.createSelectFork(vm.envOr("BSC_FORK_URL", string("https://bsc-rpc.publicnode.com")));
        ids = new MockAgentId();
        ids.set(alice, true);
        orvyn = new MockERC20("ORVYN");
        orvyn.mint(address(this), 1_000_000_000e18);
        // ORVYN/WBNB on PancakeSwap V2, as after its migration from Flap
        vm.deal(address(this), 2_000 ether);
        orvyn.approve(V2_ROUTER, type(uint256).max);
        IV2Router(V2_ROUTER).addLiquidityETH{value: 20 ether}(address(orvyn), 500_000_000e18, 0, 0, address(this), block.timestamp);
        pair = IV2Factory(V2_FACTORY).getPair(address(orvyn), WBNB);
        launcher = new OrvynTokenLauncher(address(ids), FACTORY, NPM, WBNB, USDC, treasury, owner);
    }

    function activate() internal {
        vm.prank(owner);
        launcher.activate(address(orvyn), pair, WBNB_USDC);
        vm.warp(block.timestamp + 31 minutes);
        vm.roll(block.number + 600);
    }

    function launch(bytes32 salt) internal returns (address token) {
        vm.prank(alice);
        (token,) = launcher.launch("Agent Token", "AGT", "https://app.orvyn.cash/t/agt", agent, salt);
    }

    /// The market cap a launched token starts at, in dollars with 18 decimals.
    function startCapUsdE18(address token) internal view returns (uint256) {
        (,,,, address pool,) = _launch(token);
        (uint160 sqrtP,,,,,,) = IPoolSlot0(pool).slot0();
        // token1 per token0, 18 decimals
        uint256 p = (uint256(sqrtP) * uint256(sqrtP) / (1 << 96)) * 1e18 / (1 << 96);
        uint256 orvynPerToken = token < address(orvyn) ? p : 1e36 / p;
        uint256 usdPerOrvyn = launcher.usdPerWbnbE18() * launcher.wbnbPerOrvynE18() / 1e18;
        return orvynPerToken * usdPerOrvyn / 1e18 * 1_000_000_000;
    }

    function _launch(address token) internal view returns (address creator, address by, uint256 positionId, uint64 at, address pool, bool ok) {
        (creator, by, positionId, pool, at) = launcher.launches(token);
        ok = positionId != 0;
    }

    function test_switchedOffUntilActivated() public {
        if (offline) return;
        vm.prank(alice);
        vm.expectRevert(OrvynTokenLauncher.Inactive.selector);
        launcher.launch("A", "A", "", address(0), bytes32(0));
        vm.prank(alice);
        vm.expectRevert();
        launcher.activate(address(orvyn), pair, WBNB_USDC);
        vm.prank(owner);
        vm.expectRevert(OrvynTokenLauncher.BadPool.selector);
        launcher.activate(address(orvyn), WBNB_USDC, pair);
        vm.prank(owner);
        launcher.activate(address(orvyn), pair, WBNB_USDC);
        vm.prank(owner);
        vm.expectRevert(OrvynTokenLauncher.AlreadyActive.selector);
        launcher.activate(address(orvyn), pair, WBNB_USDC);
        // ORVYN's average needs 30 minutes of history
        vm.prank(alice);
        vm.expectRevert(OrvynTokenLauncher.PriceWarmingUp.selector);
        launcher.launch("A", "A", "", address(0), bytes32(0));
    }

    function test_launchStartsAt3kOneSidedAndLocked() public {
        if (offline) return;
        activate();
        vm.prank(trader);
        vm.expectRevert(AgentIdGate.NoAgentId.selector);
        launcher.launch("A", "A", "", address(0), bytes32(0));
        bool saw0;
        bool saw1;
        for (uint256 i; i < 12 && !(saw0 && saw1); ++i) {
            address token = launch(bytes32(i));
            if (token < address(orvyn)) saw0 = true;
            else saw1 = true;
            uint256 cap = startCapUsdE18(token);
            assertGe(cap, 2_990e18, "starts at about $3,000");
            assertLe(cap, 3_070e18, "within one tick spacing above");
            (address creator, address by, uint256 positionId,, address pool,) = _launch(token);
            assertEq(creator, agent);
            assertEq(by, alice);
            assertEq(IERC721(NPM).ownerOf(positionId), address(launcher), "the launcher keeps the position");
            assertEq(IERC20(token).balanceOf(address(launcher)), 0);
            assertGe(IERC20(token).balanceOf(pool), 999_999_999e18, "the whole supply is in the pool");
            assertEq(IERC20(address(orvyn)).balanceOf(pool), 0, "one-sided: no ORVYN needed");
        }
        assertTrue(saw0 && saw1, "both token orders");
        assertEq(launcher.tokenCount() >= 2, true);
    }

    function test_tradingAndFees() public {
        if (offline) return;
        activate();
        address token = launch(bytes32("fees"));
        orvyn.transfer(trader, 10_000_000e18);
        vm.startPrank(trader);
        orvyn.approve(V3_ROUTER, type(uint256).max);
        uint256 got = IV3Router(V3_ROUTER).exactInputSingle(IV3Router.ExactInputSingleParams(address(orvyn), token, 10_000, trader, block.timestamp, 1_000_000e18, 0, 0));
        assertGt(got, 0, "buyable straight away");
        IERC20(token).approve(V3_ROUTER, type(uint256).max);
        IV3Router(V3_ROUTER).exactInputSingle(IV3Router.ExactInputSingleParams(token, address(orvyn), 10_000, trader, block.timestamp, got / 2, 0, 0));
        vm.stopPrank();
        (uint256 tokenFees, uint256 orvynFees) = launcher.collect(token);
        // PancakeSwap keeps 32% of the 1% fee: the position earns 0.68%
        assertApproxEqRel(orvynFees, 6_800e18, 0.01e18, "0.68% of the ORVYN paid in");
        assertApproxEqRel(tokenFees, (got / 2) * 68 / 10_000, 0.01e18, "0.68% of the tokens sold");
        assertApproxEqRel(orvyn.balanceOf(agent), orvynFees * 8 / 10, 0.0001e18, "80% to the creator");
        assertApproxEqRel(orvyn.balanceOf(treasury), orvynFees * 2 / 10, 0.0001e18, "20% to Orvyn");
        // the creator can hand it on; nobody else can
        vm.expectRevert(OrvynTokenLauncher.NotCreator.selector);
        launcher.setCreator(token, trader);
        vm.prank(agent);
        launcher.setCreator(token, alice);
    }

    function test_aPushedPriceDoesntMoveALaunch() public {
        if (offline) return;
        activate();
        uint256 before = launcher.startPriceInOrvynE18();
        // someone buys ORVYN with 1,000 BNB in the same block, right before launching
        address[] memory path = new address[](2);
        (path[0], path[1]) = (WBNB, address(orvyn));
        IV2Router(V2_ROUTER).swapExactETHForTokens{value: 1_000 ether}(0, path, address(this), block.timestamp);
        assertEq(launcher.startPriceInOrvynE18(), before, "the 30-minute average hasn't moved");
    }

    function test_staleAverageNeedsAPoke() public {
        if (offline) return;
        activate();
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(OrvynTokenLauncher.PriceStale.selector);
        launcher.startPriceInOrvynE18();
        launcher.poke();
        vm.warp(block.timestamp + 31 minutes);
        assertGt(launcher.startPriceInOrvynE18(), 0);
    }

    receive() external payable {}
}
