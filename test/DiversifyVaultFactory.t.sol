// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {DiversifyVault} from "../src/DiversifyVault.sol";
import {DiversifyVaultFactory} from "../src/DiversifyVaultFactory.sol";
import {VaultTestBase} from "./VaultTestBase.sol";

contract DiversifyVaultFactoryTest is VaultTestBase {
    function test_predict_equalsDeployedAddress() public {
        bytes32 salt = bytes32(uint256(42));
        address predicted = factory.predict(owner, salt);
        assertEq(predicted.code.length, 0);

        vm.expectEmit(true, true, false, true, address(factory));
        emit DiversifyVaultFactory.VaultCreated(owner, predicted, salt, operator);
        vm.prank(owner);
        address deployed = factory.create(owner, salt, _defaultParams());

        assertEq(deployed, predicted);
        assertGt(deployed.code.length, 0);
        assertEq(DiversifyVault(payable(deployed)).owner(), owner);
        assertEq(DiversifyVault(payable(deployed)).operator(), operator);
    }

    function testFuzz_predict_equalsDeployedAddress(address someOwner, bytes32 salt) public {
        vm.assume(someOwner != address(0) && someOwner.code.length == 0);
        address predicted = factory.predict(someOwner, salt);
        vm.prank(someOwner);
        address deployed = factory.create(someOwner, salt, _defaultParams());
        assertEq(deployed, predicted);
        assertEq(DiversifyVault(payable(deployed)).owner(), someOwner);
    }

    function test_predict_dependsOnOwnerAndSalt() public view {
        address a = factory.predict(owner, bytes32(uint256(1)));
        address b = factory.predict(owner, bytes32(uint256(2)));
        address c = factory.predict(stranger, bytes32(uint256(1)));
        assertTrue(a != b && a != c && b != c);
        assertTrue(a != address(vault));
    }

    function test_predict_doesNotDependOnPolicy() public {
        // The deposit address must not change with the policy the owner picks later.
        address predicted = factory.predict(owner, bytes32("p"));
        DiversifyVault.InitParams memory p = _defaultParams();
        p.maxSlippageBps = 777;
        p.feeBps = 25;
        p.feeRecipient = feeRecipient;
        vm.prank(owner);
        assertEq(factory.create(owner, bytes32("p"), p), predicted);
    }

    function test_create_onlyByOwner() public {
        vm.prank(stranger);
        vm.expectRevert(DiversifyVaultFactory.NotVaultOwner.selector);
        factory.create(owner, bytes32("s"), _defaultParams());

        // Not even with the stranger's own policy at the owner's address: the owner's slot stays free.
        assertEq(factory.predict(owner, bytes32("s")).code.length, 0);
    }

    function test_create_twiceReverts() public {
        vm.startPrank(owner);
        address v = factory.create(owner, bytes32("dup"), _defaultParams());
        vm.expectRevert(abi.encodeWithSelector(DiversifyVaultFactory.VaultAlreadyDeployed.selector, v));
        factory.create(owner, bytes32("dup"), _defaultParams());
        vm.stopPrank();
    }

    function test_depositsBeforeDeployment_arePreserved() public {
        bytes32 salt = bytes32("early");
        address predicted = factory.predict(owner, salt);
        usdc.mint(predicted, 500e18);
        vm.deal(predicted, 2 ether);

        vm.prank(owner);
        DiversifyVault v = DiversifyVault(payable(factory.create(owner, salt, _defaultParams())));
        assertEq(usdc.balanceOf(address(v)), 500e18);
        assertEq(address(v).balance, 2 ether);

        vm.prank(owner);
        v.withdraw(address(usdc), 500e18, owner);
        assertEq(usdc.balanceOf(owner), 500e18);
    }

    function test_clone_isMinimalProxyOfImplementation() public view {
        address impl = factory.implementation();
        bytes memory expected = abi.encodePacked(hex"363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3");
        assertEq(address(vault).code, expected);
        assertEq(address(vault).code.length, 45);
    }

    function test_implementation_isDeployedByFactory_andLocked() public {
        address impl = factory.implementation();
        assertGt(impl.code.length, 0);
        assertEq(DiversifyVault(payable(impl)).owner(), address(0xdead));
        // Nobody can take the implementation over.
        vm.prank(address(0xdead));
        vm.expectRevert();
        DiversifyVault(payable(impl)).initialize(address(0xdead), _defaultParams());
    }

    function test_createdVaults_areIndependent() public {
        vm.prank(stranger);
        DiversifyVault other = DiversifyVault(payable(factory.create(stranger, bytes32("x"), _defaultParams())));
        assertEq(other.owner(), stranger);
        assertEq(vault.owner(), owner);

        // The stranger's vault owner cannot touch the first vault.
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vault.withdraw(address(usdc), 1, stranger);
    }
}
