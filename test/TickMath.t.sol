// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {TickMath} from "../src/libraries/TickMath.sol";

contract TickMathHarness {
    function sqrtAt(int24 tick) external pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }
}

/// @dev Reference values were computed off-chain with 120 digit decimal arithmetic: floor(sqrt(1.0001)^tick * 2^96).
/// The library multiplies Q128 constants, so it is exact to about 1e-28 relative; the test allows 1e-15.
contract TickMathTest is Test {
    TickMathHarness internal h = new TickMathHarness();

    function test_knownValues() public view {
        assertEq(h.sqrtAt(0), 79228162514264337593543950336); // 2^96
        assertEq(h.sqrtAt(TickMath.MIN_TICK), 4295128739);
        assertEq(h.sqrtAt(TickMath.MAX_TICK), 1461446703485210103287273052203988822378723970342);

        assertApproxEqRel(h.sqrtAt(1), 79232123823359799118286999567, 1e3);
        assertApproxEqRel(h.sqrtAt(-1), 79224201403219477170569942573, 1e3);
        assertApproxEqRel(h.sqrtAt(50), 79426470787362580746886972460, 1e3);
        assertApproxEqRel(h.sqrtAt(-50), 79030349367926598376800521321, 1e3);
        assertApproxEqRel(h.sqrtAt(6931), 112040957517951813098925484552, 1e3);
        assertApproxEqRel(h.sqrtAt(-6931), 56025063284388026574112267991, 1e3);
        assertApproxEqRel(h.sqrtAt(-193000), 5106782559129848953281791, 1e3);
        assertApproxEqRel(h.sqrtAt(100000), 11755562826496067164730007768449, 1e3);
        assertApproxEqRel(h.sqrtAt(-100000), 533968626430936354154228407, 1e3);
        assertApproxEqRel(h.sqrtAt(500000), 5697689776495288729098254599936056708424, 1e3);
        assertApproxEqRel(h.sqrtAt(-500000), 1101692437043807370, 1e3);
    }

    function test_outOfRangeReverts() public {
        vm.expectRevert(abi.encodeWithSelector(TickMath.InvalidTick.selector, TickMath.MAX_TICK + 1));
        h.sqrtAt(TickMath.MAX_TICK + 1);
        vm.expectRevert(abi.encodeWithSelector(TickMath.InvalidTick.selector, TickMath.MIN_TICK - 1));
        h.sqrtAt(TickMath.MIN_TICK - 1);
    }

    function testFuzz_strictlyIncreasing(int24 tick) public view {
        tick = int24(bound(int256(tick), TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        assertLt(h.sqrtAt(tick), h.sqrtAt(tick + 1));
    }
}
