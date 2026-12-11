// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {DiversifyVault} from "../src/DiversifyVault.sol";
import {ISwapRouter02} from "../src/interfaces/IDex.sol";
import {VaultTestBase} from "./VaultTestBase.sol";
import {MockBadWETH, MockERC20, MockV3Pool} from "./mocks/Mocks.sol";

/// @dev Acts as operator and as an allowed router; on swap it tries to re-enter the vault.
contract ReentrantRouter {
    DiversifyVault internal vault;
    address internal immutable FACTORY;
    address internal immutable TOKEN;
    address internal immutable TO;

    constructor(address factory_, address token_, address to_) {
        FACTORY = factory_;
        TOKEN = token_;
        TO = to_;
    }

    function factory() external view returns (address) {
        return FACTORY;
    }

    function attack(DiversifyVault v, bytes calldata path, uint256 amountIn, uint256 minOut) external {
        vault = v;
        v.swapV3(address(this), path, amountIn, minOut);
    }

    function exactInput(ISwapRouter02.ExactInputParams calldata) external payable returns (uint256) {
        vault.forward(TOKEN, 1, TO);
        return 0;
    }
}

/// @dev Operator contract with no receive(): native refunds to it fail.
contract RejectingOperator {
    function go(DiversifyVault v, address router, bytes calldata path, uint256 amountIn, uint256 minOut) external {
        v.swapV3(router, path, amountIn, minOut);
    }
}

contract RejectingOwner {
    function withdraw(DiversifyVault v, uint256 amount) external {
        v.withdrawNative(amount, address(this));
    }
}

contract DiversifyVaultTest is VaultTestBase {
    /*//////////////////////////////////////////////////////////////
                              AUTHORIZATION
    //////////////////////////////////////////////////////////////*/

    function _ownerOnlyCalls() internal view returns (bytes[] memory calls) {
        DiversifyVault.TokenConfig[] memory cfgs = new DiversifyVault.TokenConfig[](1);
        cfgs[0] = _cfg(address(xyz), type(uint128).max, type(uint128).max, true, true, true);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        address[] memory pools = new address[](1);
        pools[0] = address(poolUsdcXyz);

        calls = new bytes[](15);
        calls[0] = abi.encodeCall(vault.withdraw, (address(usdc), 1, thief));
        calls[1] = abi.encodeCall(vault.withdrawNative, (1, thief));
        calls[2] = abi.encodeCall(vault.withdrawAll, (tokens, thief));
        calls[3] = abi.encodeCall(vault.setOperator, (thief));
        calls[4] = abi.encodeCall(vault.setGuardian, (thief));
        calls[5] = abi.encodeCall(vault.setTokenPolicies, (cfgs));
        calls[6] = abi.encodeCall(vault.setRouter, (address(r02), DiversifyVault.RouterKind.None));
        calls[7] = abi.encodeCall(vault.setDestination, (thief, true));
        calls[8] = abi.encodeCall(vault.setMaxSlippageBps, (10_000));
        calls[9] = abi.encodeCall(vault.setTwapWindow, (60));
        calls[10] = abi.encodeCall(vault.setAllowUncheckedRoutes, (true));
        calls[11] = abi.encodeCall(vault.setGasRefundCaps, (1 ether, 1 ether));
        calls[12] = abi.encodeCall(vault.unpause, ());
        calls[13] = abi.encodeCall(vault.transferOwnership, (thief));
        calls[14] = abi.encodeCall(vault.setPools, (pools, true));
    }

    function _operatorOnlyCalls() internal view returns (bytes[] memory calls) {
        address[] memory v2path = new address[](2);
        v2path[0] = address(usdc);
        v2path[1] = address(cake);
        calls = new bytes[](4);
        calls[0] = abi.encodeCall(vault.wrapNative, (1));
        calls[1] = abi.encodeCall(vault.swapV3, (address(r02), _path(address(usdc), FEE, address(cake)), 1e18, 0));
        calls[2] = abi.encodeCall(vault.swapV2, (address(r2), v2path, 1e18, 1));
        calls[3] = abi.encodeCall(vault.forward, (address(cake), 1, owner));
    }

    function test_ownerFunctions_revertForEveryoneButOwner() public {
        bytes[] memory calls = _ownerOnlyCalls();
        address[4] memory callers = [operator, guardian, stranger, thief];
        for (uint256 c; c < callers.length; ++c) {
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(callers[c]);
                (bool ok, bytes memory ret) = address(vault).call(calls[i]);
                assertFalse(ok, "owner function succeeded for non-owner");
                assertEq(
                    bytes4(ret),
                    Ownable.OwnableUnauthorizedAccount.selector,
                    string.concat("wrong error, call index ", vm.toString(i))
                );
            }
        }
    }

    function test_operatorFunctions_revertForEveryoneButOperator() public {
        bytes[] memory calls = _operatorOnlyCalls();
        address[4] memory callers = [owner, guardian, stranger, thief];
        for (uint256 c; c < callers.length; ++c) {
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(callers[c]);
                (bool ok, bytes memory ret) = address(vault).call(calls[i]);
                assertFalse(ok);
                assertEq(bytes4(ret), DiversifyVault.NotOperator.selector);
            }
        }
    }

    function test_operator_cannotPauseOrUnpause() public {
        vm.prank(operator);
        vm.expectRevert(DiversifyVault.NotOwnerOrGuardian.selector);
        vault.pause();

        vm.prank(owner);
        vault.pause();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        vault.unpause();
        assertTrue(vault.paused());
    }

    function test_guardian_canPauseButNotUnpause() public {
        vm.prank(guardian);
        vault.pause();
        assertTrue(vault.paused());

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vault.unpause();

        vm.prank(owner);
        vault.unpause();
        assertFalse(vault.paused());
    }

    function test_guardian_removedCannotPause() public {
        vm.prank(owner);
        vault.setGuardian(address(0));
        vm.prank(guardian);
        vm.expectRevert(DiversifyVault.NotOwnerOrGuardian.selector);
        vault.pause();
    }

    function test_paused_blocksEveryOperatorAction_butNotOwner() public {
        cake.mint(address(vault), 10e18);
        vm.prank(owner);
        vault.pause();

        bytes[] memory calls = _operatorOnlyCalls();
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(operator);
            (bool ok, bytes memory ret) = address(vault).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(ret), Pausable.EnforcedPause.selector);
        }

        // The owner keeps full control while paused.
        vm.startPrank(owner);
        vault.withdraw(address(cake), 10e18, owner);
        vault.withdrawNative(1 ether, owner);
        vault.setMaxSlippageBps(50);
        vm.stopPrank();
        assertEq(cake.balanceOf(owner), 10e18);
        assertEq(owner.balance, 1 ether);
    }

    function test_unpause_resumesOperator() public {
        vm.prank(owner);
        vault.pause();
        vm.prank(owner);
        vault.unpause();
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
    }

    function test_revokeOperator_blocksOldOperator() public {
        vm.prank(owner);
        vault.setOperator(address(0));
        assertEq(vault.operator(), address(0));

        vm.prank(operator);
        vm.expectRevert(DiversifyVault.NotOperator.selector);
        vault.wrapNative(1);

        // With no operator set, address(0) must not pass as "the operator".
        vm.prank(address(0));
        vm.expectRevert(DiversifyVault.NotOperator.selector);
        vault.wrapNative(1);
    }

    function test_replaceOperator() public {
        address newOp = makeAddr("newOp");
        vm.expectEmit(true, true, false, false, address(vault));
        emit DiversifyVault.OperatorSet(operator, newOp);
        vm.prank(owner);
        vault.setOperator(newOp);

        vm.prank(operator);
        vm.expectRevert(DiversifyVault.NotOperator.selector);
        vault.wrapNative(1);
        vm.prank(newOp);
        vault.wrapNative(1);
    }

    function test_ownership_isTwoStep() public {
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        vault.transferOwnership(newOwner);
        assertEq(vault.owner(), owner);
        assertEq(vault.pendingOwner(), newOwner);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vault.acceptOwnership();

        vm.prank(newOwner);
        vault.acceptOwnership();
        assertEq(vault.owner(), newOwner);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vault.withdraw(address(usdc), 1, owner);

        // Operator keeps working for the new owner and cannot touch ownership.
        vm.prank(operator);
        vault.wrapNative(1);
        vm.prank(newOwner);
        vault.withdraw(address(usdc), 1e18, newOwner);
        assertEq(usdc.balanceOf(newOwner), 1e18);
    }

    function test_renounceOwnership_isDisabled() public {
        vm.prank(owner);
        vm.expectRevert(DiversifyVault.RenounceDisabled.selector);
        vault.renounceOwnership();
        assertEq(vault.owner(), owner);
    }

    /*//////////////////////////////////////////////////////////////
                              INITIALIZATION
    //////////////////////////////////////////////////////////////*/

    function test_initialize_onlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vault.initialize(thief, _defaultParams());

        vm.prank(owner);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vault.initialize(owner, _defaultParams());
    }

    function test_implementation_isLocked() public {
        DiversifyVault impl = DiversifyVault(payable(factory.implementation()));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(thief, _defaultParams());
        assertEq(impl.owner(), address(0xdead));
        assertEq(impl.operator(), address(0));
    }

    function test_initialize_appliesParams() public view {
        assertEq(vault.owner(), owner);
        assertEq(vault.operator(), operator);
        assertEq(vault.guardian(), guardian);
        assertEq(vault.wrappedNative(), address(weth));
        assertEq(vault.maxSlippageBps(), SLIPPAGE);
        assertEq(vault.twapWindow(), WINDOW);
        assertFalse(vault.allowUncheckedRoutes());
        assertEq(vault.feeBps(), 0);
        assertEq(vault.gasRefundCapPerTx(), 0);
        assertTrue(vault.isDestination(destination));
        assertTrue(vault.allowedPool(address(poolUsdcCake)));
        assertFalse(vault.allowedPool(address(poolUsdcXyz)));
        (DiversifyVault.RouterKind kind, address f) = vault.routerInfo(address(r02));
        assertEq(uint8(kind), uint8(DiversifyVault.RouterKind.V3Router02));
        assertEq(f, address(v3f));
        (uint128 perTrade, uint128 perDay, bool allowIn, bool allowOut, bool allowHop) =
            vault.tokenPolicy(address(usdc));
        assertEq(perTrade, CAP_TRADE);
        assertEq(perDay, CAP_DAY);
        assertTrue(allowIn);
        assertFalse(allowOut);
        assertFalse(allowHop);
    }

    function _expectInitRevert(DiversifyVault.InitParams memory p, bytes4 selector) internal {
        vm.prank(owner);
        vm.expectRevert(selector);
        factory.create(owner, keccak256(abi.encode(selector)), p);
    }

    function test_initialize_validation() public {
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = 101;
        p.feeRecipient = feeRecipient;
        _expectInitRevert(p, DiversifyVault.InvalidFee.selector);

        p = _defaultParams();
        p.feeBps = 10; // fee without recipient
        _expectInitRevert(p, DiversifyVault.InvalidFee.selector);

        p = _defaultParams();
        p.maxSlippageBps = 10_001;
        _expectInitRevert(p, DiversifyVault.InvalidSlippage.selector);

        p = _defaultParams();
        p.twapWindow = 59;
        _expectInitRevert(p, DiversifyVault.InvalidTwapWindow.selector);

        p = _defaultParams();
        p.wrappedNative = address(0);
        _expectInitRevert(p, DiversifyVault.ZeroAddress.selector);

        p = _defaultParams();
        p.destinations[0] = address(0);
        _expectInitRevert(p, DiversifyVault.ZeroAddress.selector);

        p = _defaultParams();
        p.pools[0] = address(0);
        _expectInitRevert(p, DiversifyVault.ZeroAddress.selector);

        // The wrapped-native token must be a contract, not a typo'd or undeployed address.
        p = _defaultParams();
        p.wrappedNative = stranger;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.NotAContract.selector, stranger));
        factory.create(owner, bytes32("eoa"), p);

        p = _defaultParams();
        p.routers[0] = DiversifyVault.RouterConfig(address(usdc), DiversifyVault.RouterKind.V3Router02); // no factory()
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.InvalidRouter.selector, address(usdc)));
        factory.create(owner, bytes32("x"), p);
    }

    function test_initialize_maxFeeAccepted() public {
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = 100;
        p.feeRecipient = feeRecipient;
        DiversifyVault v = _deploy(p, bytes32("fee100"));
        assertEq(v.feeBps(), 100);
        assertEq(v.MAX_FEE_BPS(), 100);
    }

    function _deploy(DiversifyVault.InitParams memory p, bytes32 salt) internal returns (DiversifyVault v) {
        vm.prank(owner);
        v = DiversifyVault(payable(factory.create(owner, salt, p)));
        usdc.mint(address(v), 100_000e18);
        vm.deal(address(v), 10 ether);
    }

    /*//////////////////////////////////////////////////////////////
                               V3 SWAPS
    //////////////////////////////////////////////////////////////*/

    function test_swapV3_happyPath_router02() public {
        uint256 amountIn = 100e18;
        uint256 minOut = _floorOneHop(amountIn, FEE, SLIPPAGE);

        vm.expectEmit(true, true, true, true, address(vault));
        emit DiversifyVault.Swapped(address(r02), address(usdc), address(cake), amountIn, 0, 99.7e18);
        uint256 out = _swapUsdcCake(amountIn, minOut);

        assertEq(out, 99.7e18);
        assertEq(cake.balanceOf(address(vault)), 99.7e18);
        assertEq(usdc.balanceOf(address(vault)), 100_000e18 - amountIn);
        assertEq(usdc.allowance(address(vault), address(r02)), 0);
        assertEq(r02.lastRecipient(), address(vault));
        assertEq(r02.lastAmountIn(), amountIn);
        assertEq(r02.lastMinOut(), minOut);
        assertEq(vault.spentToday(address(usdc)), amountIn);
    }

    function test_swapV3_classicRouter_getsDeadline() public {
        vm.prank(operator);
        vault.swapV3(
            address(rClassic), _path(address(usdc), FEE, address(cake)), 100e18, _floorOneHop(100e18, FEE, SLIPPAGE)
        );
        assertEq(rClassic.lastDeadline(), block.timestamp);
        assertEq(rClassic.lastRecipient(), address(vault));
        assertEq(cake.balanceOf(address(vault)), 99.7e18);
    }

    function test_swapV3_multiHop() public {
        r02.setRateBps(9990);
        bytes memory path = _path3(address(usdc), 500, address(mid), 500, address(cake));
        uint256 hop1 = (100e18 * 999_500) / 1_000_000;
        uint256 expected = (hop1 * 999_500) / 1_000_000;
        uint256 floor = (expected * 9_900 + 9_999) / 10_000;

        (uint256 quotedExpected, uint256 quotedFloor) = vault.quoteV3(address(r02), path, 100e18);
        assertEq(quotedExpected, expected);
        assertEq(quotedFloor, floor);

        vm.prank(operator);
        vault.swapV3(address(r02), path, 100e18, floor);
        assertEq(cake.balanceOf(address(vault)), 99.9e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, floor - 1, floor));
        vault.swapV3(address(r02), path, 100e18, floor - 1);
    }

    function test_swapV3_routerNotAllowed() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.RouterNotAllowed.selector, stranger));
        vault.swapV3(stranger, _path(address(usdc), FEE, address(cake)), 1e18, 0);

        // A V2 router is not a V3 router.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.RouterNotAllowed.selector, address(r2)));
        vault.swapV3(address(r2), _path(address(usdc), FEE, address(cake)), 1e18, 0);
    }

    function test_swapV3_ownerCanRemoveRouter() public {
        vm.prank(owner);
        vault.setRouter(address(r02), DiversifyVault.RouterKind.None);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.RouterNotAllowed.selector, address(r02)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, 0);
    }

    function test_setRouter_rejectsNonRouters() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.InvalidRouter.selector, address(usdc)));
        vault.setRouter(address(usdc), DiversifyVault.RouterKind.V3Router02);

        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.setRouter(address(0), DiversifyVault.RouterKind.V2);
        vm.stopPrank();
    }

    function test_swapV3_outputTokenPolicies() public {
        // usdc is allowIn only: it cannot be the bought token.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, address(usdc)));
        vault.swapV3(address(r02), _path(address(cake), FEE, address(usdc)), 1e18, 0);

        // Listed with every flag off, and never listed.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, address(xyz)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(xyz)), 1e18, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, thief));
        vault.swapV3(address(r02), _path(address(usdc), FEE, thief), 1e18, 0);
    }

    /// @dev allowOut alone does not let the operator spend a token.
    function test_swapV3_inputNotAllowed() public {
        cake.mint(address(vault), 10e18);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenInNotAllowed.selector, address(cake)));
        vault.swapV3(address(r02), _path(address(cake), FEE, address(feeOut)), 1e18, 0);
    }

    function test_swapV3_hopTokens() public {
        bytes memory viaXyz = _path3(address(usdc), FEE, address(xyz), FEE, address(cake));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.HopTokenNotAllowed.selector, address(xyz)));
        vault.swapV3(address(r02), viaXyz, 1e18, 0);

        // allowIn / allowOut tokens may be hops too (here: cake as a hop towards feeOut).
        _allowPool(address(_pool(address(usdc), address(cake), 500)));
        _allowPool(address(_pool(address(cake), address(feeOut), 500)));
        bytes memory viaCake = _path3(address(usdc), 500, address(cake), 500, address(feeOut));
        r02.setRateBps(10_000); // the 1% token fee on feeOut is then the only loss besides pool fees
        (, uint256 floor) = vault.quoteV3(address(r02), viaCake, 10e18);
        vm.prank(operator);
        vault.swapV3(address(r02), viaCake, 10e18, floor);
    }

    function test_swapV3_sameTokenRejected() public {
        _setPolicy(address(usdc), CAP_TRADE, CAP_DAY, true, true, false);
        vm.prank(operator);
        vm.expectRevert(DiversifyVault.SameToken.selector);
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(usdc)), 1e18, 0);
    }

    function test_swapV3_invalidPaths() public {
        bytes[] memory bad = new bytes[](5);
        bad[0] = "";
        bad[1] = abi.encodePacked(address(usdc));
        bad[2] = abi.encodePacked(address(usdc), uint24(FEE)); // truncated hop
        bad[3] = bytes.concat(_path(address(usdc), FEE, address(cake)), hex"00"); // trailing byte
        bytes memory fivePools = abi.encodePacked(address(usdc));
        for (uint256 i; i < 4; ++i) {
            fivePools = bytes.concat(fivePools, abi.encodePacked(uint24(500), address(mid)));
        }
        bad[4] = bytes.concat(fivePools, abi.encodePacked(uint24(500), address(cake)));
        assertEq(bad[4].length, 20 + 5 * 23);
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(operator);
            vm.expectRevert(DiversifyVault.InvalidPath.selector);
            vault.swapV3(address(r02), bad[i], 1e18, 0);
        }
    }

    function test_swapV3_poolMissingOrOracleBroken() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotFound.selector, address(usdc), address(cake), 500));
        vault.swapV3(address(r02), _path(address(usdc), 500, address(cake)), 1e18, 0);

        poolUsdcCake.setBroken(true);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.OracleUnavailable.selector, address(poolUsdcCake)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, 0);
    }

    function test_swapV3_zeroAmount() public {
        vm.prank(operator);
        vm.expectRevert(DiversifyVault.ZeroAmount.selector);
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 0, 0);
    }

    /*//////////////////////////////////////////////////////////////
                              POOL ALLOWLIST
    //////////////////////////////////////////////////////////////*/

    function test_pools_sameTokensOtherFeeTier_notAllowlisted_reverts() public {
        // A pool of the very same pair at another fee tier exists in the factory, with a TWAP the operator may have
        // prepared. Without the owner's approval the swap must not touch it.
        MockV3Pool other = _pool(address(usdc), address(cake), 500);
        bytes memory path = _path(address(usdc), 500, address(cake));
        uint256 minOut = _floorOneHop(100e18, 500, SLIPPAGE);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, address(other)));
        vault.swapV3(address(r02), path, 100e18, minOut);

        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, address(other)));
        vault.quoteV3(address(r02), path, 100e18);

        // The owner approves it: the same call now works.
        _allowPool(address(other));
        vm.prank(operator);
        vault.swapV3(address(r02), path, 100e18, minOut);
        assertEq(cake.balanceOf(address(vault)), 99.7e18);
    }

    function test_pools_manipulatedUnlistedPoolCannotLowerTheFloor() public {
        // The attacker seeds a pool whose TWAP says "1 USDC = 0.001 CAKE" so that a terrible minOut passes the floor.
        MockV3Pool rigged = _pool(address(usdc), address(cake), 10_000);
        bool usdcIsToken0 = address(usdc) < address(cake);
        rigged.setTick(usdcIsToken0 ? int24(-69_000) : int24(69_000), WINDOW);
        bytes memory path = _path(address(usdc), 10_000, address(cake));
        r02.setRateBps(10); // router pays 0.1%

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, address(rigged)));
        vault.swapV3(address(r02), path, 100e18, 1);
        assertEq(cake.balanceOf(address(vault)), 0);
    }

    function test_pools_revokedPoolStopsSwaps() public {
        address[] memory pools = new address[](1);
        pools[0] = address(poolUsdcCake);
        vm.expectEmit(true, false, false, true, address(vault));
        emit DiversifyVault.PoolSet(address(poolUsdcCake), false);
        vm.prank(owner);
        vault.setPools(pools, false);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, address(poolUsdcCake)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, _floorOneHop(1e18, FEE, SLIPPAGE));
    }

    function test_pools_everyHopMustBeAllowed() public {
        // First hop allowed, second hop (mid -> cake at 3000) is a different, unlisted pool.
        MockV3Pool unlisted = _pool(address(mid), address(cake), FEE);
        bytes memory path = _path3(address(usdc), 500, address(mid), FEE, address(cake));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, address(unlisted)));
        vault.swapV3(address(r02), path, 10e18, 0);

        _allowPool(address(unlisted));
        (, uint256 floor) = vault.quoteV3(address(r02), path, 10e18);
        vm.prank(operator);
        vault.swapV3(address(r02), path, 10e18, floor);
    }

    function test_pools_setPoolsBatchAndValidation() public {
        address[] memory pools = new address[](2);
        pools[0] = address(poolUsdcXyz);
        pools[1] = makeAddr("somePool");
        vm.prank(owner);
        vault.setPools(pools, true);
        assertTrue(vault.allowedPool(pools[0]) && vault.allowedPool(pools[1]));
        vm.prank(owner);
        vault.setPools(pools, false);
        assertFalse(vault.allowedPool(pools[0]) || vault.allowedPool(pools[1]));

        pools[1] = address(0);
        vm.prank(owner);
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.setPools(pools, true);
    }

    function test_oracle_insufficientHistoryAndNonsenseFailClosedWithCleanError() public {
        bytes memory path = _path(address(usdc), FEE, address(cake));
        // observe() reverting ("OLD": not enough stored observations for the window).
        poolUsdcCake.setBroken(true);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.OracleUnavailable.selector, address(poolUsdcCake)));
        vault.swapV3(address(r02), path, 1e18, 0);
        poolUsdcCake.setBroken(false);

        // A mean tick outside the tick range is not a price.
        poolUsdcCake.setTickCumulativeDelta(int56(1e15));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.OracleUnavailable.selector, address(poolUsdcCake)));
        vault.swapV3(address(r02), path, 1e18, 0);
    }

    /*//////////////////////////////////////////////////////////////
                                  CAPS
    //////////////////////////////////////////////////////////////*/

    function test_caps_perTradeBoundary() public {
        _swapUsdcCake(CAP_TRADE, _floorOneHop(CAP_TRADE, FEE, SLIPPAGE));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerTrade.selector, CAP_TRADE + 1, CAP_TRADE));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), CAP_TRADE + 1, 0);
    }

    function test_caps_perDay_accumulateAndRollOverAtUtcMidnight() public {
        uint256 minOut = _floorOneHop(CAP_TRADE, FEE, SLIPPAGE);
        // Three full trades fill the 3000 daily cap.
        vm.warp(dayStart + 1 days - 10 minutes);
        _swapUsdcCake(CAP_TRADE, minOut);
        _swapUsdcCake(CAP_TRADE, minOut);
        _swapUsdcCake(CAP_TRADE, minOut);
        assertEq(vault.spentToday(address(usdc)), CAP_DAY);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerDay.selector, 1e18, 0));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, _floorOneHop(1e18, FEE, SLIPPAGE));

        // 20 minutes later it is the next UTC day: the cap is fresh even though far less than 24h passed.
        vm.warp(dayStart + 1 days + 10 minutes);
        assertEq(vault.spentToday(address(usdc)), 0);
        _swapUsdcCake(CAP_TRADE, minOut);
        assertEq(vault.spentToday(address(usdc)), CAP_TRADE);
    }

    function test_caps_zeroCapBlocksSpending() public {
        _setPolicy(address(usdc), 0, CAP_DAY, true, false, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerTrade.selector, 1, 0));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1, 0);

        _setPolicy(address(usdc), CAP_TRADE, 0, true, false, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerDay.selector, 1, 0));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1, 0);
    }

    function test_caps_loweringCapAppliesToSpentAmount() public {
        _swapUsdcCake(CAP_TRADE, _floorOneHop(CAP_TRADE, FEE, SLIPPAGE));
        _setPolicy(address(usdc), CAP_TRADE, 500e18, true, false, false); // below what is already spent today
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerDay.selector, 1e18, 0));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, _floorOneHop(1e18, FEE, SLIPPAGE));
    }

    function test_caps_areIndependentPerToken() public {
        uint256 minOut = _floorOneHop(CAP_TRADE, FEE, SLIPPAGE);
        _swapUsdcCake(CAP_TRADE, minOut);
        _swapUsdcCake(CAP_TRADE, minOut);
        _swapUsdcCake(CAP_TRADE, minOut);
        // USDT still has its own full allowance.
        uint256 usdtMin = _floorOneHop(1_000e6, FEE, SLIPPAGE);
        vm.prank(operator);
        vault.swapV3(address(r02), _path(address(usdt), FEE, address(cake)), 1_000e6, usdtMin);
        assertEq(vault.spentToday(address(usdt)), 1_000e6);
    }

    function testFuzz_caps_dayTotalNeverExceedsCap(uint256 a1, uint256 a2, uint256 a3) public {
        a1 = bound(a1, 1e18, CAP_TRADE);
        a2 = bound(a2, 1e18, CAP_TRADE);
        a3 = bound(a3, 1e18, CAP_TRADE);
        uint256[3] memory amounts = [a1, a2, a3];
        uint256 spent;
        for (uint256 i; i < 3; ++i) {
            uint256 minOut = _floorOneHop(amounts[i], FEE, SLIPPAGE);
            vm.prank(operator);
            try vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), amounts[i], minOut) {
                spent += amounts[i];
            } catch (bytes memory ret) {
                assertEq(bytes4(ret), DiversifyVault.ExceedsMaxPerDay.selector);
                assertGt(spent + amounts[i], CAP_DAY);
            }
        }
        assertLe(spent, CAP_DAY);
        assertEq(vault.spentToday(address(usdc)), spent);
    }

    /*//////////////////////////////////////////////////////////////
                              TWAP GUARD
    //////////////////////////////////////////////////////////////*/

    function test_twap_minOutAtFloorPasses_oneBelowReverts() public {
        uint256 floor = _floorOneHop(100e18, FEE, SLIPPAGE);
        (uint256 expected, uint256 quotedFloor) =
            vault.quoteV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18);
        assertEq(expected, 99.7e18);
        assertEq(quotedFloor, floor);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, floor - 1, floor));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18, floor - 1);

        _swapUsdcCake(100e18, floor);
    }

    function test_twap_sandwichableMinOutReverts() public {
        uint256 floor = _floorOneHop(100e18, FEE, SLIPPAGE);
        uint256[3] memory lows = [uint256(0), 1, floor / 2];
        for (uint256 i; i < lows.length; ++i) {
            vm.prank(operator);
            vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, lows[i], floor));
            vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18, lows[i]);
        }
        assertEq(cake.balanceOf(address(vault)), 0);
    }

    function test_twap_tightSlippage() public {
        vm.prank(owner);
        vault.setMaxSlippageBps(0);
        // Floor is now exactly the TWAP price net of the pool fee.
        _swapUsdcCake(100e18, 99.7e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, 99.7e18 - 1, 99.7e18));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18, 99.7e18 - 1);
    }

    function test_twap_ownerCanDisableGuard_only_explicitly() public {
        vm.prank(owner);
        vault.setMaxSlippageBps(10_000);
        _swapUsdcCake(100e18, 0);
        assertEq(cake.balanceOf(address(vault)), 99.7e18);
    }

    function test_twap_nonZeroTick_bothDirections() public {
        poolUsdcCake.setTick(6931, WINDOW);
        bool usdcIsToken0 = address(usdc) < address(cake);
        // price of token1 in token0 = 1.0001^6931 = 1.999836...
        uint256 priceFwd = usdcIsToken0 ? 1.999836340196775e18 : 0.5000409182991467e18;
        uint256 priceRev = usdcIsToken0 ? 0.5000409182991467e18 : 1.999836340196775e18;

        (uint256 fwd,) = vault.quoteV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18);
        (uint256 rev,) = vault.quoteV3(address(r02), _path(address(cake), FEE, address(usdc)), 1e18);
        assertApproxEqRel(fwd, (priceFwd * 997) / 1000, 1e9); // 1e-9 relative
        assertApproxEqRel(rev, (priceRev * 997) / 1000, 1e9);
    }

    function test_twap_realisticPriceGuardsRealisticTrade() public {
        // 1 USDC (token units) buys ~2 CAKE per the TWAP; a router that pays only 1:1 fails the guard-sized minOut.
        poolUsdcCake.setTick(6931, WINDOW);
        bool usdcIsToken0 = address(usdc) < address(cake);
        if (!usdcIsToken0) poolUsdcCake.setTick(-6931, WINDOW);

        (, uint256 floor) = vault.quoteV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18);
        assertApproxEqRel(floor, (199.9836e18 * 997 * 99) / (1000 * 100), 1e12);

        r02.setRateBps(20_000); // router pays 2x (mock pays from inventory)
        _swapUsdcCake(100e18, floor);
        assertEq(cake.balanceOf(address(vault)), 200e18);

        // A minOut that would be fine at a 1:1 price is now far below the guard.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, 98e18, floor));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18, 98e18);
    }

    function test_twap_meanTickRoundsTowardsNegativeInfinity() public {
        bytes memory path = _path(address(usdc), FEE, address(cake));
        poolUsdcCake.setTick(-6, WINDOW);
        (uint256 atMinus6,) = vault.quoteV3(address(r02), path, 1e18);
        poolUsdcCake.setTick(-5, WINDOW);
        (uint256 atMinus5,) = vault.quoteV3(address(r02), path, 1e18);
        assertTrue(atMinus6 != atMinus5);

        // cumulative delta of -5 ticks * window - 1 second of tick -5 less: mean = -5.0005 -> floor = -6.
        poolUsdcCake.setTickCumulativeDelta(int56(-5) * int56(uint56(WINDOW)) - 1);
        (uint256 q,) = vault.quoteV3(address(r02), path, 1e18);
        assertEq(q, atMinus6);

        // Positive deltas truncate towards zero (= floor for positives).
        poolUsdcCake.setTickCumulativeDelta(int56(5) * int56(uint56(WINDOW)) + 1);
        (uint256 qp,) = vault.quoteV3(address(r02), path, 1e18);
        poolUsdcCake.setTick(5, WINDOW);
        (uint256 q5,) = vault.quoteV3(address(r02), path, 1e18);
        assertEq(qp, q5);
    }

    function test_twap_usesConfiguredWindow() public {
        poolUsdcCake.setExpectedWindow(WINDOW);
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));

        vm.prank(owner);
        vault.setTwapWindow(600);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.OracleUnavailable.selector, address(poolUsdcCake)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 10e18, 0);

        poolUsdcCake.setExpectedWindow(600);
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
    }

    /*//////////////////////////////////////////////////////////////
                         OUTPUT CHECKS (BALANCE DELTA)
    //////////////////////////////////////////////////////////////*/

    function test_output_routerDiversionIsCaught() public {
        uint256 minOut = _floorOneHop(100e18, FEE, SLIPPAGE);
        r02.setRecipientOverride(thief); // router pays someone else and still "succeeds"
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.InsufficientOutput.selector, 0, minOut));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 100e18, minOut);
        assertEq(cake.balanceOf(thief), 0, "reverted swap must not pay the thief");
    }

    function test_output_routerRevertBubbles() public {
        r02.setRateBps(9000);
        vm.prank(operator);
        vm.expectRevert("Too little received");
        vault.swapV3(
            address(r02), _path(address(usdc), FEE, address(cake)), 100e18, _floorOneHop(100e18, FEE, SLIPPAGE)
        );
    }

    function test_output_feeOnTransferOutputUsesBalanceDelta() public {
        // Router sends 99.7, the 1% token fee leaves 98.703 in the vault.
        bytes memory path = _path(address(usdc), FEE, address(feeOut));
        uint256 floor = _floorOneHop(100e18, FEE, SLIPPAGE); // 98.703e18
        assertEq(floor, 98.703e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.InsufficientOutput.selector, 98.703e18, 99e18));
        vault.swapV3(address(r02), path, 100e18, 99e18);

        vm.prank(operator);
        uint256 out = vault.swapV3(address(r02), path, 100e18, floor);
        assertEq(out, 98.703e18);
        assertEq(feeOut.balanceOf(address(vault)), 98.703e18);
    }

    function test_approval_isResetEvenIfRouterTakesLess() public {
        r02.setPullBps(5_000); // router only pulls half of what it was approved for
        uint256 minOut = _floorOneHop(100e18, FEE, SLIPPAGE);
        _swapUsdcCake(100e18, minOut);
        assertEq(usdc.allowance(address(vault), address(r02)), 0);

        // USDT-style token (approve reverts from non-zero to non-zero, no return values).
        vm.prank(operator);
        vault.swapV3(address(r02), _path(address(usdt), FEE, address(cake)), 100e6, _floorOneHop(100e6, FEE, SLIPPAGE));
        assertEq(usdt.allowance(address(vault), address(r02)), 0);
        vm.prank(operator);
        vault.swapV3(address(r02), _path(address(usdt), FEE, address(cake)), 100e6, _floorOneHop(100e6, FEE, SLIPPAGE));
        assertEq(usdt.allowance(address(vault), address(r02)), 0);
    }

    function test_usdtStyleInput_andWithdraw() public {
        vm.prank(operator);
        uint256 out = vault.swapV3(
            address(r02), _path(address(usdt), FEE, address(cake)), 500e6, _floorOneHop(500e6, FEE, SLIPPAGE)
        );
        assertEq(out, (500e6 * 9970) / 10_000);
        assertEq(usdt.balanceOf(address(vault)), 100_000e6 - 500e6);

        vm.prank(owner);
        vault.withdraw(address(usdt), 1_000e6, owner);
        assertEq(usdt.balanceOf(owner), 1_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                                   FEE
    //////////////////////////////////////////////////////////////*/

    function test_fee_takenFromAmountIn_countsTowardsCaps_twapUsesNet() public {
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = 50;
        p.feeRecipient = feeRecipient;
        DiversifyVault v = _deploy(p, bytes32("fee"));

        // Net input is 99.5; the guard is computed on the net amount.
        uint256 netFloor = _floorOneHop(99.5e18, FEE, SLIPPAGE);
        bytes memory path = _path(address(usdc), FEE, address(cake));

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, netFloor - 1, netFloor));
        v.swapV3(address(r02), path, 100e18, netFloor - 1);

        vm.expectEmit(true, true, true, true, address(v));
        emit DiversifyVault.Swapped(
            address(r02), address(usdc), address(cake), 100e18, 0.5e18, (99.5e18 * 9970) / 10_000
        );
        vm.prank(operator);
        v.swapV3(address(r02), path, 100e18, netFloor);

        assertEq(usdc.balanceOf(feeRecipient), 0.5e18);
        assertEq(r02.lastAmountIn(), 99.5e18);
        assertEq(usdc.balanceOf(address(v)), 100_000e18 - 100e18);
        assertEq(v.spentToday(address(usdc)), 100e18, "caps count the gross amount");
    }

    function test_fee_capIsEnforcedOnGrossAmount() public {
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = 100;
        p.feeRecipient = feeRecipient;
        DiversifyVault v = _deploy(p, bytes32("fee2"));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerTrade.selector, CAP_TRADE + 1, CAP_TRADE));
        v.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), CAP_TRADE + 1, 0);
    }

    function testFuzz_fee_neverExceedsOnePercent(uint256 amountIn, uint16 bps) public {
        bps = uint16(bound(bps, 1, 100));
        amountIn = bound(amountIn, 1e18, CAP_TRADE);
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = bps;
        p.feeRecipient = feeRecipient;
        DiversifyVault v = _deploy(p, keccak256(abi.encode(amountIn, bps)));

        uint256 net = amountIn - (amountIn * bps) / 10_000;
        vm.prank(operator);
        v.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), amountIn, _floorOneHop(net, FEE, SLIPPAGE));
        assertLe(usdc.balanceOf(feeRecipient), amountIn / 100);
        assertEq(usdc.balanceOf(feeRecipient), (amountIn * bps) / 10_000);
    }

    /*//////////////////////////////////////////////////////////////
                              GAS REFUND
    //////////////////////////////////////////////////////////////*/

    function _enableRefund(uint128 perTx, uint128 perDay) internal {
        vm.prank(owner);
        vault.setGasRefundCaps(perTx, perDay);
        vm.txGasPrice(1 gwei);
    }

    function test_gasRefund_defaultsToZero() public {
        vm.txGasPrice(1 gwei);
        uint256 before = operator.balance;
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
        assertEq(operator.balance, before);
        assertEq(address(vault).balance, 10 ether);
    }

    function test_gasRefund_cappedPerTx() public {
        _enableRefund(1e12, 1 ether);
        uint256 before = operator.balance;
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
        assertEq(operator.balance - before, 1e12);
        assertEq(vault.gasRefundedToday(), 1e12);
    }

    function test_gasRefund_tracksGasUsedBelowCap() public {
        _enableRefund(1 ether, 1 ether);
        uint256 before = operator.balance;
        uint256 g = gasleft();
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
        g -= gasleft();
        uint256 refund = operator.balance - before;
        // At least the 21k intrinsic gas, at most everything the call used plus intrinsic and calldata gas.
        assertGt(refund, 21_000 * 1 gwei);
        assertLt(refund, (g + 21_000 + 16 * 260) * 1 gwei);
    }

    function test_gasRefund_cappedPerDay_andResets() public {
        _enableRefund(1e14, 2.5e14);
        uint256 minOut = _floorOneHop(10e18, FEE, SLIPPAGE);
        uint256 before = operator.balance;
        _swapUsdcCake(10e18, minOut);
        _swapUsdcCake(10e18, minOut);
        _swapUsdcCake(10e18, minOut);
        _swapUsdcCake(10e18, minOut);
        assertEq(operator.balance - before, 2.5e14, "day cap binds: 1e14 + 1e14 + 0.5e14 + 0");
        assertEq(vault.gasRefundedToday(), 2.5e14);

        vm.warp(dayStart + 1 days + 1);
        assertEq(vault.gasRefundedToday(), 0);
        before = operator.balance;
        _swapUsdcCake(10e18, minOut);
        assertEq(operator.balance - before, 1e14);
    }

    function test_gasRefund_cannotExceedVaultBalance() public {
        vm.deal(address(vault), 5e11);
        _enableRefund(1e12, 1 ether);
        uint256 before = operator.balance;
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
        assertEq(operator.balance - before, 5e11);
        assertEq(address(vault).balance, 0);

        // No native left: swaps still work, nothing is refunded.
        _swapUsdcCake(10e18, _floorOneHop(10e18, FEE, SLIPPAGE));
    }

    function test_gasRefund_failsClosedIfOperatorCannotReceive() public {
        RejectingOperator rej = new RejectingOperator();
        vm.startPrank(owner);
        vault.setOperator(address(rej));
        vault.setGasRefundCaps(1e12, 1 ether);
        vm.stopPrank();
        vm.txGasPrice(1 gwei);
        bytes memory path = _path(address(usdc), FEE, address(cake));
        uint256 minOut = _floorOneHop(10e18, FEE, SLIPPAGE);
        vm.expectRevert(DiversifyVault.GasRefundFailed.selector);
        rej.go(vault, address(r02), path, 10e18, minOut);
    }

    function test_gasRefund_onlyOwnerSetsCaps() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        vault.setGasRefundCaps(1 ether, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                                  V2
    //////////////////////////////////////////////////////////////*/

    function _v2path() internal view returns (address[] memory path) {
        path = new address[](2);
        path[0] = address(usdc);
        path[1] = address(cake);
    }

    function test_swapV2_disabledByDefault() public {
        vm.prank(operator);
        vm.expectRevert(DiversifyVault.UncheckedRoutesDisabled.selector);
        vault.swapV2(address(r2), _v2path(), 10e18, 1);
    }

    function test_swapV2_whenOwnerOptsIn() public {
        vm.prank(owner);
        vault.setAllowUncheckedRoutes(true);

        vm.prank(operator);
        uint256 out = vault.swapV2(address(r2), _v2path(), 100e18, 90e18);
        assertEq(out, 99.7e18);
        assertEq(cake.balanceOf(address(vault)), 99.7e18);
        assertEq(usdc.allowance(address(vault), address(r2)), 0);
        assertEq(r2.lastDeadline(), block.timestamp);
        assertEq(vault.spentToday(address(usdc)), 100e18);

        vm.prank(owner);
        vault.setAllowUncheckedRoutes(false);
        vm.prank(operator);
        vm.expectRevert(DiversifyVault.UncheckedRoutesDisabled.selector);
        vault.swapV2(address(r2), _v2path(), 100e18, 90e18);
    }

    function test_swapV2_enforcesPolicy() public {
        vm.prank(owner);
        vault.setAllowUncheckedRoutes(true);
        vm.startPrank(operator);

        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.RouterNotAllowed.selector, address(r02)));
        vault.swapV2(address(r02), _v2path(), 1e18, 1); // a V3 router

        vm.expectRevert(DiversifyVault.ZeroAmount.selector);
        vault.swapV2(address(r2), _v2path(), 1e18, 0); // no minimum at all

        address[] memory toXyz = _v2path();
        toXyz[1] = address(xyz);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, address(xyz)));
        vault.swapV2(address(r2), toXyz, 1e18, 1);

        address[] memory viaXyz = new address[](3);
        viaXyz[0] = address(usdc);
        viaXyz[1] = address(xyz);
        viaXyz[2] = address(cake);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.HopTokenNotAllowed.selector, address(xyz)));
        vault.swapV2(address(r2), viaXyz, 1e18, 1);

        address[] memory single = new address[](1);
        single[0] = address(usdc);
        vm.expectRevert(DiversifyVault.InvalidPath.selector);
        vault.swapV2(address(r2), single, 1e18, 1);

        address[] memory same = _v2path();
        same[1] = address(usdc);
        vm.expectRevert(DiversifyVault.SameToken.selector);
        vault.swapV2(address(r2), same, 1e18, 1);

        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerTrade.selector, CAP_TRADE + 1, CAP_TRADE));
        vault.swapV2(address(r2), _v2path(), CAP_TRADE + 1, 1);
        vm.stopPrank();
    }

    function test_swapV2_feeAndFeeOnTransferOutput() public {
        DiversifyVault.InitParams memory p = _defaultParams();
        p.feeBps = 100;
        p.feeRecipient = feeRecipient;
        p.allowUncheckedRoutes = true;
        DiversifyVault v = _deploy(p, bytes32("v2fee"));

        address[] memory path = _v2path();
        path[1] = address(feeOut);
        // Router sends 99 * 0.997 = 98.703, token fee 1% -> 97.71597 arrives.
        vm.prank(operator);
        uint256 out = v.swapV2(address(r2), path, 100e18, 97e18);
        assertEq(out, 97.71597e18);
        assertEq(usdc.balanceOf(feeRecipient), 1e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.InsufficientOutput.selector, 97.71597e18, 98e18));
        v.swapV2(address(r2), path, 100e18, 98e18);
    }

    /*//////////////////////////////////////////////////////////////
                         WRAP NATIVE / FORWARD
    //////////////////////////////////////////////////////////////*/

    function test_wrapNative() public {
        vm.expectEmit(false, false, false, true, address(vault));
        emit DiversifyVault.NativeWrapped(3 ether);
        vm.prank(operator);
        vault.wrapNative(3 ether);
        assertEq(weth.balanceOf(address(vault)), 3 ether);
        assertEq(address(vault).balance, 7 ether);

        vm.prank(operator);
        vm.expectRevert(DiversifyVault.ZeroAmount.selector);
        vault.wrapNative(0);

        vm.prank(operator);
        vm.expectRevert();
        vault.wrapNative(100 ether);
    }

    function test_wrapNative_mustMintExactlyTheWrappedAmount() public {
        for (uint256 i; i < 3; ++i) {
            uint256 mintBps = i == 0 ? 0 : (i == 1 ? 9_999 : 10_001); // nothing, one bps short, one bps over
            MockBadWETH bad = new MockBadWETH(mintBps);
            DiversifyVault.InitParams memory p = _defaultParams();
            p.wrappedNative = address(bad);
            DiversifyVault v = _deploy(p, keccak256(abi.encode("bad", i)));

            uint256 expectedGot = (1 ether * mintBps) / 10_000;
            vm.prank(operator);
            vm.expectRevert(abi.encodeWithSelector(DiversifyVault.WrapMismatch.selector, 1 ether, expectedGot));
            v.wrapNative(1 ether);
            assertEq(address(v).balance, 10 ether, "failed wrap must keep the native coin");
        }
    }

    function test_forward_toOwnerAndRegisteredDestination() public {
        cake.mint(address(vault), 100e18);
        vm.startPrank(operator);
        vm.expectEmit(true, true, false, true, address(vault));
        emit DiversifyVault.Forwarded(address(cake), owner, 10e18);
        vault.forward(address(cake), 10e18, owner);
        vault.forward(address(cake), 20e18, destination);
        vm.stopPrank();
        assertEq(cake.balanceOf(owner), 10e18);
        assertEq(cake.balanceOf(destination), 20e18);
    }

    function test_forward_rejectsEverythingElse() public {
        cake.mint(address(vault), 100e18);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, thief));
        vault.forward(address(cake), 1e18, thief);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, address(0)));
        vault.forward(address(cake), 1e18, address(0));
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, operator));
        vault.forward(address(cake), 1e18, operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, address(vault)));
        vault.forward(address(cake), 1e18, address(vault));
        // Input tokens (the principal) are not bought tokens and cannot be forwarded, even to the owner.
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, address(usdc)));
        vault.forward(address(usdc), 1e18, owner);
        vm.expectRevert(DiversifyVault.ZeroAmount.selector);
        vault.forward(address(cake), 0, owner);
        vm.stopPrank();
        assertEq(cake.balanceOf(thief), 0);
    }

    function test_forward_destinationLifecycle() public {
        cake.mint(address(vault), 100e18);
        vm.prank(owner);
        vault.setDestination(destination, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, destination));
        vault.forward(address(cake), 1e18, destination);

        vm.expectEmit(true, false, false, true, address(vault));
        emit DiversifyVault.DestinationSet(thief, true);
        vm.prank(owner);
        vault.setDestination(thief, true);
        vm.prank(operator);
        vault.forward(address(cake), 1e18, thief);
        assertEq(cake.balanceOf(thief), 1e18);

        vm.prank(owner);
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.setDestination(address(0), true);
    }

    function test_forward_followsOwnershipTransfer() public {
        cake.mint(address(vault), 10e18);
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        vault.transferOwnership(newOwner);
        vm.prank(newOwner);
        vault.acceptOwnership();

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, owner));
        vault.forward(address(cake), 1e18, owner);
        vm.prank(operator);
        vault.forward(address(cake), 1e18, newOwner);
    }

    /*//////////////////////////////////////////////////////////////
                               OWNER FUNDS
    //////////////////////////////////////////////////////////////*/

    function test_withdraw_ownerTakesAnythingAnywhere() public {
        vm.startPrank(owner);
        vault.withdraw(address(usdc), 10e18, thief);
        vault.withdraw(address(usdt), 10e6, stranger);
        vault.withdrawNative(1 ether, stranger);
        vm.stopPrank();
        assertEq(usdc.balanceOf(thief), 10e18);
        assertEq(usdt.balanceOf(stranger), 10e6);
        assertEq(stranger.balance, 1 ether);
    }

    function test_withdraw_zeroAddressRejected() public {
        vm.startPrank(owner);
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.withdraw(address(usdc), 1, address(0));
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.withdrawNative(1, address(0));
        address[] memory none = new address[](0);
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.withdrawAll(none, address(0));
        vm.stopPrank();
    }

    function test_withdrawAll_tokensAndNative() public {
        cake.mint(address(vault), 5e18);
        address[] memory tokens = new address[](4);
        tokens[0] = address(usdc);
        tokens[1] = address(usdt);
        tokens[2] = address(cake);
        tokens[3] = address(xyz); // zero balance is skipped
        vm.prank(owner);
        vault.withdrawAll(tokens, owner);
        assertEq(usdc.balanceOf(owner), 100_000e18);
        assertEq(usdt.balanceOf(owner), 100_000e6);
        assertEq(cake.balanceOf(owner), 5e18);
        assertEq(owner.balance, 10 ether);
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(address(vault).balance, 0);
    }

    function test_withdrawNative_failureReverts() public {
        RejectingOwner rej = new RejectingOwner();
        vm.prank(owner);
        vault.transferOwnership(address(rej));
        vm.prank(address(rej));
        vault.acceptOwnership();
        vm.expectRevert(DiversifyVault.NativeTransferFailed.selector);
        rej.withdraw(vault, 1 ether);
    }

    function test_receive_acceptsNativeAndEmits() public {
        vm.deal(stranger, 2 ether);
        vm.expectEmit(true, false, false, true, address(vault));
        emit DiversifyVault.NativeReceived(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(vault).balance, 11 ether);
    }

    /*//////////////////////////////////////////////////////////////
                           OWNER POLICY SETTERS
    //////////////////////////////////////////////////////////////*/

    function test_setters_validateAndEmit() public {
        vm.startPrank(owner);
        vm.expectRevert(DiversifyVault.InvalidSlippage.selector);
        vault.setMaxSlippageBps(10_001);
        vm.expectRevert(DiversifyVault.InvalidTwapWindow.selector);
        vault.setTwapWindow(59);

        vm.expectEmit(false, false, false, true, address(vault));
        emit DiversifyVault.TwapWindowSet(60);
        vault.setTwapWindow(60);
        vm.expectEmit(false, false, false, true, address(vault));
        emit DiversifyVault.MaxSlippageSet(10_000);
        vault.setMaxSlippageBps(10_000);

        DiversifyVault.TokenConfig[] memory cfgs = new DiversifyVault.TokenConfig[](1);
        cfgs[0] = _cfg(address(0), 1, 1, true, true, true);
        vm.expectRevert(DiversifyVault.ZeroAddress.selector);
        vault.setTokenPolicies(cfgs);
        vm.stopPrank();
    }

    function test_basketChange_batchSetter_oneTransaction() public {
        MockERC20 dog = new MockERC20("Dog", "DOG", 18);
        MockERC20 cat = new MockERC20("Cat", "CAT", 18);
        DiversifyVault.TokenConfig[] memory cfgs = new DiversifyVault.TokenConfig[](3);
        cfgs[0] = _cfg(address(dog), 0, 0, false, true, false);
        cfgs[1] = _cfg(address(cat), 0, 0, false, true, false);
        cfgs[2] = _cfg(address(cake), 0, 0, false, false, false); // remove cake from the basket

        vm.expectEmit(true, false, false, true, address(vault));
        emit DiversifyVault.TokenPolicySet(address(dog), false, true, false, 0, 0);
        vm.prank(owner);
        vault.setTokenPolicies(cfgs);

        (,, bool inDog, bool outDog,) = vault.tokenPolicy(address(dog));
        (,, bool inCake, bool outCake,) = vault.tokenPolicy(address(cake));
        assertFalse(inDog);
        assertTrue(outDog);
        assertFalse(inCake || outCake);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.TokenOutNotAllowed.selector, address(cake)));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, 0);
    }

    /*//////////////////////////////////////////////////////////////
                               REENTRANCY
    //////////////////////////////////////////////////////////////*/

    function test_reentrancy_routerCannotReenterVault() public {
        ReentrantRouter evil = new ReentrantRouter(address(v3f), address(cake), owner);
        cake.mint(address(vault), 10e18);
        vm.startPrank(owner);
        vault.setOperator(address(evil));
        vault.setRouter(address(evil), DiversifyVault.RouterKind.V3Router02);
        vm.stopPrank();

        bytes memory path = _path(address(usdc), FEE, address(cake));
        uint256 minOut = _floorOneHop(10e18, FEE, SLIPPAGE);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        evil.attack(vault, path, 10e18, minOut);
    }

    /*//////////////////////////////////////////////////////////////
                             FUZZ: ACCESS
    //////////////////////////////////////////////////////////////*/

    function testFuzz_forward_onlyOwnerOrRegistered(address to) public {
        vm.assume(to != destination && to != owner);
        cake.mint(address(vault), 1e18);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, to));
        vault.forward(address(cake), 1e18, to);
    }

    function testFuzz_nobodyButOperatorCanSwap(address caller) public {
        vm.assume(caller != operator);
        vm.prank(caller);
        vm.expectRevert(DiversifyVault.NotOperator.selector);
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), 1e18, 0);
    }

    function testFuzz_minOutBelowFloorAlwaysReverts(uint256 amountIn, uint256 minOut) public {
        amountIn = bound(amountIn, 1e6, CAP_TRADE);
        uint256 floor = _floorOneHop(amountIn, FEE, SLIPPAGE);
        minOut = bound(minOut, 0, floor - 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, minOut, floor));
        vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), amountIn, minOut);
    }
}
