// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {Deploy} from "../script/Deploy.s.sol";

contract DeployScriptTest is Test {
    function test_refusesMainnets() public {
        Deploy script = new Deploy();
        uint256[4] memory mainnets = [uint256(1), 56, 137, 8453];
        for (uint256 i; i < mainnets.length; ++i) {
            vm.chainId(mainnets[i]);
            vm.expectRevert(abi.encodeWithSelector(Deploy.ChainNotAllowed.selector, mainnets[i]));
            script.run();
        }
    }

    function test_deploysOnTestnetsAndAnvil() public {
        Deploy script = new Deploy();
        uint256[3] memory allowed = [uint256(31337), 11155111, 97];
        for (uint256 i; i < allowed.length; ++i) {
            vm.chainId(allowed[i]);
            address factory = address(script.run());
            assertGt(factory.code.length, 0);
        }
    }
}
