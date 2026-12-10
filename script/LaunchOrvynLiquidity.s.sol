// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "../src/launch/TickMath.sol";
import {INonfungiblePositionManager, IPancakeV3Pool} from "../src/launch/IPancake.sol";

interface IV2Pair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function token0() external view returns (address);
    function mint(address to) external returns (uint256 liquidity);
}

interface IWBNB {
    function deposit() external payable;
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IV3Slot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint32, bool);
}

/// Launch day for ORVYN, in this order, from the owner wallet:
///   1. PancakeSwap V2: ORVYN + BNB into the ORVYN/WBNB pair. This sets ORVYN's price. Sent to the
///      pair and minted directly, not through the router: someone left 1 wei of WBNB in the empty
///      pair (reserves 0 / 1), which makes the router refuse any first deposit.
///   2. PancakeSwap V3 (1%): the ORVYN/WBNB pool starts at the V2 pair's price, and gets ORVYN only,
///      from that price upwards (one-sided: buyers there only push the price up).
/// Env: DEPLOYER_PRIVATE_KEY (the owner), V2_ORVYN and V2_BNB (whole tokens / BNB, decimals allowed
/// as wei via *_WEI), V3_ORVYN (whole tokens). The V3 position NFT goes to the owner.
contract LaunchOrvynLiquidity is Script {
    address constant ORVYN = 0x0D1b2F77bbeFf76c907fA2BC4C3d6B7dc5145C35;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant V2_PAIR = 0x546738B598c10512CD7bc8c1B94B76f66EE39da5;
    address constant V3_POOL = 0x0FF2924e5E062E688C7d027da2BE1e958c7a6CdB;
    INonfungiblePositionManager constant POSITIONS = INonfungiblePositionManager(0x46A15B0b27311cedF172AB29E4f4766fbE7F4364);
    uint24 constant FEE = 10_000;
    int24 constant SPACING = 200; // the 1% tier

    function run() external {
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address owner = vm.addr(key);
        uint256 v2Orvyn = vm.envUint("V2_ORVYN") * 1 ether;
        uint256 v2Bnb = vm.envOr("V2_BNB_WEI", uint256(0));
        if (v2Bnb == 0) v2Bnb = vm.envUint("V2_BNB") * 1 ether;
        uint256 v3Orvyn = vm.envUint("V3_ORVYN") * 1 ether;

        vm.startBroadcast(key);
        _v2(owner, v2Orvyn, v2Bnb);
        _v3(owner, v3Orvyn);
        vm.stopBroadcast();
    }

    /// 1. V2: both sides; this sets ORVYN's price. The owner is tax-exempt, so the pair gets all of it.
    function _v2(address owner, uint256 orvyn, uint256 bnb) internal {
        (uint112 r0, uint112 r1,) = IV2Pair(V2_PAIR).getReserves();
        // only for the first deposit: anything bigger than dust already there means someone priced it
        require(r0 < 1e9 && r1 < 1e9, "V2 pair already has liquidity");
        IWBNB(WBNB).deposit{value: bnb}();
        IWBNB(WBNB).transfer(V2_PAIR, bnb);
        IERC20(ORVYN).transfer(V2_PAIR, orvyn);
        uint256 lp = IV2Pair(V2_PAIR).mint(owner);
        console.log("V2 LP tokens", lp);
    }

    /// 2. V3: start at the V2 price (ORVYN is token0 in both: price = WBNB per ORVYN), ORVYN only,
    /// from just above that price to the top.
    function _v3(address owner, uint256 orvyn) internal {
        (uint112 r0, uint112 r1,) = IV2Pair(V2_PAIR).getReserves();
        (uint256 rOrvyn, uint256 rWbnb) = IV2Pair(V2_PAIR).token0() == ORVYN ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint160 sqrtStart = uint160(Math.sqrt(Math.mulDiv(rWbnb, 1 << 192, rOrvyn)));
        (uint160 already,,,,,,) = IV3Slot0(V3_POOL).slot0();
        if (already == 0) {
            IPancakeV3Pool(V3_POOL).initialize(sqrtStart);
        } else {
            // someone initialized it first: go on only if it's within 1% of the V2 price
            uint256 a = uint256(already);
            uint256 lo = Math.mulDiv(sqrtStart, 995, 1000);
            uint256 hi = Math.mulDiv(sqrtStart, 1005, 1000);
            require(a >= lo && a <= hi, "V3 pool was initialized at another price");
            sqrtStart = already;
        }
        int24 tick = TickMath.getTickAtSqrtRatio(sqrtStart);
        IERC20(ORVYN).approve(address(POSITIONS), orvyn);
        INonfungiblePositionManager.MintParams memory p = INonfungiblePositionManager.MintParams({
            token0: ORVYN,
            token1: WBNB,
            fee: FEE,
            tickLower: _ceil(tick + 1, SPACING),
            tickUpper: (TickMath.MAX_TICK / SPACING) * SPACING,
            amount0Desired: orvyn,
            amount1Desired: 0,
            amount0Min: 0,
            amount1Min: 0,
            recipient: owner,
            deadline: block.timestamp + 600
        });
        (uint256 id,, uint256 used0, uint256 used1) = POSITIONS.mint(p);
        console.log("V2 reserves ORVYN / WBNB", rOrvyn, rWbnb);
        console.log("V3 start tick", tick);
        console.log("V3 position", id);
        console.log("V3 ORVYN in", used0);
        console.log("V3 WBNB in (should be 0)", used1);
    }

    function _ceil(int24 t, int24 s) internal pure returns (int24) {
        int24 f = (t / s) * s;
        if (t < 0 && f != t) f -= s;
        return f == t ? t : f + s;
    }
}
