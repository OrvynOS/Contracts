// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "../src/launch/TickMath.sol";

contract TickMathTest is Test {
    function test_knownPrices() public pure {
        assertEq(TickMath.getSqrtRatioAtTick(0), 1 << 96);
        assertEq(TickMath.getSqrtRatioAtTick(TickMath.MIN_TICK), TickMath.MIN_SQRT_RATIO);
        assertEq(TickMath.getSqrtRatioAtTick(TickMath.MAX_TICK), TickMath.MAX_SQRT_RATIO);
        // each power-of-two tick is the square of the one below it (checks every constant)
        for (uint256 k = 1; k < 20; ++k) {
            uint256 a = TickMath.getSqrtRatioAtTick(int24(int256(1 << (k - 1))));
            uint256 b = TickMath.getSqrtRatioAtTick(int24(int256(1 << k)));
            assertApproxEqRel(b, a * a / (1 << 96), 1e9, "power of two");
        }
    }

    function testFuzz_tickAtPrice(int24 tick) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        uint160 p = TickMath.getSqrtRatioAtTick(tick);
        assertEq(TickMath.getTickAtSqrtRatio(p), tick);
        assertEq(TickMath.getTickAtSqrtRatio(TickMath.getSqrtRatioAtTick(tick + 1) - 1), tick);
    }
}
