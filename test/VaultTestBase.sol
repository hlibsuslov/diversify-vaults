// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {DiversifyVault} from "../src/DiversifyVault.sol";
import {DiversifyVaultFactory} from "../src/DiversifyVaultFactory.sol";
import {
    MockERC20,
    MockFeeToken,
    MockUSDT,
    MockWETH,
    MockV3Factory,
    MockV3Pool,
    MockV3Router,
    MockV2Router
} from "./mocks/Mocks.sol";

/// @dev Shared fixture: one vault for `owner` with `operator`, mock tokens, pools (all at tick 0, i.e. price 1) and
/// routers that pay 99.7% of the input.
abstract contract VaultTestBase is Test {
    DiversifyVaultFactory internal factory;
    DiversifyVault internal vault;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal guardian = makeAddr("guardian");
    address internal stranger = makeAddr("stranger");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal destination = makeAddr("destination");
    address internal thief = makeAddr("thief");

    MockERC20 internal usdc;
    MockERC20 internal cake;
    MockERC20 internal mid; // hop-only token
    MockERC20 internal xyz; // never allowed
    MockUSDT internal usdt;
    MockWETH internal weth;
    MockFeeToken internal feeOut; // 1% transfer fee

    MockV3Factory internal v3f;
    MockV3Router internal r02; // SwapRouter02 / SmartRouter shape
    MockV3Router internal rClassic; // SwapRouter shape (deadline)
    MockV2Router internal r2;
    MockV3Pool internal poolUsdcCake;
    MockV3Pool internal poolUsdtCake;
    MockV3Pool internal poolUsdcMid;
    MockV3Pool internal poolMidCake;
    MockV3Pool internal poolUsdcFeeOut;
    MockV3Pool internal poolUsdcXyz;

    uint32 internal constant WINDOW = 1800;
    uint24 internal constant FEE = 3000;
    uint128 internal constant CAP_TRADE = 1_000e18;
    uint128 internal constant CAP_DAY = 3_000e18;
    uint16 internal constant SLIPPAGE = 100;
    /// @dev 12:00 UTC on some day, so day rollover tests have room on both sides.
    uint256 internal dayStart;

    function setUp() public virtual {
        uint256 someTime = 1_800_000_000; // a variable: literal arithmetic would not truncate
        dayStart = (someTime / 1 days) * 1 days;
        vm.warp(dayStart + 12 hours);

        usdc = new MockERC20("USD Coin", "USDC", 18);
        cake = new MockERC20("Cake", "CAKE", 18);
        mid = new MockERC20("Mid", "MID", 18);
        xyz = new MockERC20("Scam", "XYZ", 18);
        usdt = new MockUSDT();
        weth = new MockWETH();
        feeOut = new MockFeeToken(100);

        v3f = new MockV3Factory();
        r02 = new MockV3Router(address(v3f));
        rClassic = new MockV3Router(address(v3f));
        r2 = new MockV2Router();

        poolUsdcCake = _pool(address(usdc), address(cake), FEE);
        poolUsdtCake = _pool(address(usdt), address(cake), FEE);
        poolUsdcMid = _pool(address(usdc), address(mid), 500);
        poolMidCake = _pool(address(mid), address(cake), 500);
        poolUsdcFeeOut = _pool(address(usdc), address(feeOut), FEE);
        poolUsdcXyz = _pool(address(usdc), address(xyz), FEE);

        factory = new DiversifyVaultFactory();
        vm.prank(owner);
        vault = DiversifyVault(payable(factory.create(owner, bytes32("salt"), _defaultParams())));

        // Router inventories (routers pay outputs from their own balance).
        for (uint256 i; i < 2; ++i) {
            address router = i == 0 ? address(r02) : address(rClassic);
            cake.mint(router, type(uint128).max);
            feeOut.mint(router, type(uint128).max);
            mid.mint(router, type(uint128).max);
            xyz.mint(router, type(uint128).max);
        }
        cake.mint(address(r2), type(uint128).max);
        feeOut.mint(address(r2), type(uint128).max);
        mid.mint(address(r2), type(uint128).max);

        usdc.mint(address(vault), 100_000e18);
        usdt.mint(address(vault), 100_000e6);
        vm.deal(address(vault), 10 ether);
        vm.deal(operator, 1 ether);
    }

    function _pool(address a, address b, uint24 fee) internal returns (MockV3Pool p) {
        p = new MockV3Pool();
        p.setTick(0, WINDOW);
        v3f.setPool(a, b, fee, address(p));
    }

    function _defaultParams() internal view returns (DiversifyVault.InitParams memory p) {
        p.operator = operator;
        p.guardian = guardian;
        p.wrappedNative = address(weth);
        p.maxSlippageBps = SLIPPAGE;
        p.twapWindow = WINDOW;
        p.allowUncheckedRoutes = false;

        p.tokens = new DiversifyVault.TokenConfig[](7);
        p.tokens[0] = _cfg(address(usdc), CAP_TRADE, CAP_DAY, true, false, false);
        p.tokens[1] = _cfg(address(usdt), 1_000e6, 3_000e6, true, false, false);
        p.tokens[2] = _cfg(address(weth), 10e18, 30e18, true, false, false);
        p.tokens[3] = _cfg(address(cake), 0, 0, false, true, false);
        p.tokens[4] = _cfg(address(feeOut), 0, 0, false, true, false);
        p.tokens[5] = _cfg(address(mid), 0, 0, false, false, true);
        p.tokens[6] = _cfg(address(xyz), 0, 0, false, false, false); // listed but with every flag off

        p.routers = new DiversifyVault.RouterConfig[](3);
        p.routers[0] = DiversifyVault.RouterConfig(address(r02), DiversifyVault.RouterKind.V3Router02);
        p.routers[1] = DiversifyVault.RouterConfig(address(rClassic), DiversifyVault.RouterKind.V3Classic);
        p.routers[2] = DiversifyVault.RouterConfig(address(r2), DiversifyVault.RouterKind.V2);

        p.destinations = new address[](1);
        p.destinations[0] = destination;

        // Only these pools may be crossed. poolUsdcXyz and every pool a test creates later are NOT allowed.
        p.pools = new address[](5);
        p.pools[0] = address(poolUsdcCake);
        p.pools[1] = address(poolUsdtCake);
        p.pools[2] = address(poolUsdcMid);
        p.pools[3] = address(poolMidCake);
        p.pools[4] = address(poolUsdcFeeOut);
    }

    function _cfg(address token, uint128 perTrade, uint128 perDay, bool allowIn, bool allowOut, bool allowHop)
        internal
        pure
        returns (DiversifyVault.TokenConfig memory)
    {
        return DiversifyVault.TokenConfig(
            token, DiversifyVault.TokenPolicy(perTrade, perDay, allowIn, allowOut, allowHop)
        );
    }

    function _path(address a, uint24 fee, address b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, fee, b);
    }

    function _path3(address a, uint24 f1, address m, uint24 f2, address b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, f1, m, f2, b);
    }

    /// @dev What the vault demands for a one-hop route at price 1: input minus pool fee, minus slippage, rounded up.
    function _floorOneHop(uint256 netIn, uint24 poolFee, uint256 slippageBps) internal pure returns (uint256) {
        uint256 expected = (netIn * (1_000_000 - poolFee)) / 1_000_000;
        return (expected * (10_000 - slippageBps) + 9_999) / 10_000;
    }

    function _swapUsdcCake(uint256 amountIn, uint256 minOut) internal returns (uint256) {
        vm.prank(operator);
        return vault.swapV3(address(r02), _path(address(usdc), FEE, address(cake)), amountIn, minOut);
    }

    function _allowPool(address pool) internal {
        address[] memory pools = new address[](1);
        pools[0] = pool;
        vm.prank(owner);
        vault.setPools(pools, true);
    }

    function _setPolicy(address token, uint128 perTrade, uint128 perDay, bool allowIn, bool allowOut, bool allowHop)
        internal
    {
        DiversifyVault.TokenConfig[] memory cfgs = new DiversifyVault.TokenConfig[](1);
        cfgs[0] = _cfg(token, perTrade, perDay, allowIn, allowOut, allowHop);
        vm.prank(owner);
        vault.setTokenPolicies(cfgs);
    }
}
