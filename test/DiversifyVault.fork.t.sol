// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DiversifyVault} from "../src/DiversifyVault.sol";
import {DiversifyVaultFactory} from "../src/DiversifyVaultFactory.sol";
import {ISwapRouter02, ISwapRouterClassic} from "../src/interfaces/IDex.sol";
import {TickMath} from "../src/libraries/TickMath.sol";

interface IQuoterV2 {
    function quoteExactInput(bytes memory path, uint256 amountIn)
        external
        returns (
            uint256 amountOut,
            uint160[] memory sqrtPriceX96AfterList,
            uint32[] memory initializedTicksCrossedList,
            uint256 gasEstimate
        );
}

contract TickMathForkHarness {
    function sqrtAt(int24 tick) external pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }
}

/// @dev Fork tests run against live pools. They need an RPC endpoint in the environment and are skipped otherwise:
///   FORK_BSC_RPC=https://bsc-rpc.publicnode.com      FORK_ETH_RPC=https://ethereum-rpc.publicnode.com
/// Optional: FORK_BSC_BLOCK / FORK_ETH_BLOCK to pin a block (needs an archive endpoint).
/// Router, factory and token addresses are the ones verified in apps/server/src/chains/evm/dexes.ts.
abstract contract ForkBase is Test {
    DiversifyVaultFactory internal factory;
    DiversifyVault internal vault;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal thief = makeAddr("thief");

    struct Market {
        address tokenIn;
        address tokenOut;
        address router;
        address quoter;
        uint24 fee;
        uint256 amountIn;
    }

    function _forkOrSkip(string memory rpcVar, string memory blockVar) internal {
        string memory rpc = vm.envOr(rpcVar, string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        uint256 pinned = vm.envOr(blockVar, uint256(0));
        if (pinned == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, pinned);
        factory = new DiversifyVaultFactory();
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

    function _create(DiversifyVault.InitParams memory p, bytes32 salt) internal returns (DiversifyVault v) {
        vm.prank(owner);
        v = DiversifyVault(payable(factory.create(owner, salt, p)));
    }

    function _quote(Market memory m, bytes memory path) internal returns (uint256 amountOut) {
        (amountOut,,,) = IQuoterV2(m.quoter).quoteExactInput(path, m.amountIn);
    }

    function _onePool(Market memory m) internal pure returns (bytes memory) {
        return abi.encodePacked(m.tokenIn, m.fee, m.tokenOut);
    }

    /// @dev Core scenario shared by both chains: a real swap with minOut from the on-chain quoter passes the guard,
    /// a minOut that would allow a sandwich does not, and a tight slippage setting rejects an otherwise fine minOut.
    function _swapAndGuard(Market memory m, DiversifyVault v) internal {
        bytes memory path = _onePool(m);
        uint256 quoted = _quote(m, path);
        uint256 floor = _expectationMatchesQuoter(m, v, path, quoted);
        _rejectsSandwichableMinOut(m, v, path, quoted, floor);
        _swapAtQuote(m, v, path, quoted);
        _tightSlippageRejects(m, v, path, quoted);
    }

    /// @dev The on-chain TWAP math must agree with the live pool price (same pair, a few minutes of drift at most).
    function _expectationMatchesQuoter(Market memory m, DiversifyVault v, bytes memory path, uint256 quoted)
        internal
        view
        returns (uint256 floor)
    {
        uint256 expected;
        (expected, floor) = v.quoteV3(m.router, path, m.amountIn);
        console.log("quoter out", quoted);
        console.log("TWAP expected", expected);
        console.log("guard floor", floor);
        assertApproxEqRel(expected, quoted, 0.02e18, "TWAP expectation far from the quoter");
        assertGe((quoted * 9_950) / 10_000, floor, "test premise: spot vs TWAP drift is below the guard's slippage");
    }

    function _rejectsSandwichableMinOut(
        Market memory m,
        DiversifyVault v,
        bytes memory path,
        uint256 quoted,
        uint256 floor
    ) internal {
        uint256[3] memory lows = [uint256(0), quoted / 2, floor - 1];
        for (uint256 i; i < lows.length; ++i) {
            vm.prank(operator);
            vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, lows[i], floor));
            v.swapV3(m.router, path, m.amountIn, lows[i]);
        }
    }

    /// @dev minOut = 0.5% below the quoter, the way the engine would set it.
    function _swapAtQuote(Market memory m, DiversifyVault v, bytes memory path, uint256 quoted) internal {
        uint256 minOut = (quoted * 9_950) / 10_000;
        uint256 inBefore = IERC20(m.tokenIn).balanceOf(address(v));
        uint256 outBefore = IERC20(m.tokenOut).balanceOf(address(v));

        vm.prank(operator);
        uint256 gasBefore = gasleft();
        uint256 out = v.swapV3(m.router, path, m.amountIn, minOut);
        console.log("swapV3 gas (1 hop)", gasBefore - gasleft());

        assertGe(out, minOut);
        assertEq(IERC20(m.tokenOut).balanceOf(address(v)) - outBefore, out);
        assertEq(inBefore - IERC20(m.tokenIn).balanceOf(address(v)), m.amountIn);
        assertEq(IERC20(m.tokenIn).allowance(address(v), m.router), 0, "router allowance must be reset");
    }

    /// @dev With a 0.01% tolerance a minOut 5% below the quote is no longer acceptable.
    function _tightSlippageRejects(Market memory m, DiversifyVault v, bytes memory path, uint256 quoted) internal {
        vm.prank(owner);
        v.setMaxSlippageBps(1);
        (, uint256 tightFloor) = v.quoteV3(m.router, path, m.amountIn);
        uint256 lowMinOut = (quoted * 9_500) / 10_000;
        assertLt(lowMinOut, tightFloor);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, lowMinOut, tightFloor));
        v.swapV3(m.router, path, m.amountIn, lowMinOut);
    }

    /// @dev After a swap the operator can only hand bought tokens to the owner or a registered destination.
    function _forwardAndWithdraw(DiversifyVault v, address tokenOut) internal {
        uint256 bal = IERC20(tokenOut).balanceOf(address(v));
        assertGt(bal, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.DestinationNotAllowed.selector, thief));
        v.forward(tokenOut, bal, thief);

        vm.prank(operator);
        v.forward(tokenOut, bal / 2, owner);
        assertEq(IERC20(tokenOut).balanceOf(owner), bal / 2);

        vm.prank(owner);
        v.withdrawAll(_one(tokenOut), thief);
        assertEq(IERC20(tokenOut).balanceOf(address(v)), 0);
        assertGt(IERC20(tokenOut).balanceOf(thief), 0);
    }

    function _one(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
    }

    /// @dev Our tick -> sqrt price table agrees with what a live pool reports for its own current tick.
    function _checkTickMath(address pool) internal {
        TickMathForkHarness h = new TickMathForkHarness();
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSignature("slot0()"));
        assertTrue(ok);
        (uint160 sqrtPriceX96, int24 tick) = abi.decode(ret, (uint160, int24));
        assertLe(h.sqrtAt(tick), sqrtPriceX96);
        assertGt(h.sqrtAt(tick + 1), sqrtPriceX96);
    }
}

contract DiversifyVaultForkBscTest is ForkBase {
    // dexes.ts, chain "bsc"
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant PANCAKE_V3_SWAP_ROUTER = 0x1b81D678ffb9C0263b24A97847620C99d213eB14; // classic SwapRouter
    address internal constant PANCAKE_V3_QUOTER = 0xB048Bbc1Ee6b733FFfCFb9e9CeF7375518e25997;
    address internal constant PANCAKE_V3_FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    // CAKE: https://tokens.pancakeswap.finance/pancakeswap-extended.json (chainId 56)
    address internal constant CAKE = 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82;
    // PancakeSwap SmartRouter (V3 part has the SwapRouter02 shape), https://developer.pancakeswap.finance/contracts/v3/addresses
    // Its factory() was read on-chain and equals PANCAKE_V3_FACTORY.
    address internal constant PANCAKE_SMART_ROUTER = 0x13f4EA83D0bd40E75C8222255bc855a974568Dd4;

    // Live pools (PancakeV3Factory.getPool), the ones the owner allowlists. The 0.05% USDT/CAKE pool is a real, liquid
    // pool of the same pair that the owner did NOT allowlist.
    address internal constant POOL_USDT_CAKE_2500 = 0x7f51c8AaA6B0599aBd16674e2b17FEc7a9f674A1;
    address internal constant POOL_USDT_WBNB_500 = 0x36696169C63e42cd08ce11f5deeBbCeBae652050;
    address internal constant POOL_WBNB_CAKE_2500 = 0x133B3D95bAD5405d14d53473671200e9342896BF;
    address internal constant POOL_USDT_CAKE_500_UNLISTED = 0x8ec186cD1Ad51c380Bd23fDe29f852226647616c;

    uint24 internal constant FEE_USDT_CAKE = 2500;
    uint24 internal constant FEE_USDT_WBNB = 500;
    uint24 internal constant FEE_WBNB_CAKE = 2500;

    function setUp() public {
        _forkOrSkip("FORK_BSC_RPC", "FORK_BSC_BLOCK");

        DiversifyVault.InitParams memory p;
        p.operator = operator;
        p.wrappedNative = WBNB;
        p.maxSlippageBps = 300;
        p.twapWindow = 300;
        p.tokens = new DiversifyVault.TokenConfig[](3);
        p.tokens[0] = _cfg(USDT, 20_000e18, 100_000e18, true, false, false);
        p.tokens[1] = _cfg(CAKE, 0, 0, false, true, false);
        p.tokens[2] = _cfg(WBNB, 0, 0, false, false, true);
        p.routers = new DiversifyVault.RouterConfig[](2);
        p.routers[0] = DiversifyVault.RouterConfig(PANCAKE_V3_SWAP_ROUTER, DiversifyVault.RouterKind.V3Classic);
        p.routers[1] = DiversifyVault.RouterConfig(PANCAKE_SMART_ROUTER, DiversifyVault.RouterKind.V3Router02);
        p.pools = new address[](3);
        p.pools[0] = POOL_USDT_CAKE_2500;
        p.pools[1] = POOL_USDT_WBNB_500;
        p.pools[2] = POOL_WBNB_CAKE_2500;
        vault = _create(p, bytes32("bsc"));
        deal(USDT, address(vault), 50_000e18);
    }

    function _market(address router) internal pure returns (Market memory) {
        return Market({
            tokenIn: USDT,
            tokenOut: CAKE,
            router: router,
            quoter: PANCAKE_V3_QUOTER,
            fee: FEE_USDT_CAKE,
            amountIn: 1_000e18
        });
    }

    function test_bsc_routerFactoriesMatchDexesTs() public view {
        (, address f1) = vault.routerInfo(PANCAKE_V3_SWAP_ROUTER);
        (, address f2) = vault.routerInfo(PANCAKE_SMART_ROUTER);
        assertEq(f1, PANCAKE_V3_FACTORY);
        assertEq(f2, PANCAKE_V3_FACTORY);
    }

    function test_bsc_usdtToCake_pancakeSwapRouter_guardAndSwap() public {
        _swapAndGuard(_market(PANCAKE_V3_SWAP_ROUTER), vault);
    }

    function test_bsc_usdtToCake_smartRouter_guardAndSwap() public {
        _swapAndGuard(_market(PANCAKE_SMART_ROUTER), vault);
    }

    function test_bsc_multiHop_viaWbnb() public {
        bytes memory path = abi.encodePacked(USDT, FEE_USDT_WBNB, WBNB, FEE_WBNB_CAKE, CAKE);
        Market memory m = _market(PANCAKE_V3_SWAP_ROUTER);
        uint256 quoted = _quote(m, path);
        (, uint256 floor) = vault.quoteV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn);
        uint256 minOut = (quoted * 9_900) / 10_000;
        assertGe(minOut, floor);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.MinOutBelowTwapFloor.selector, quoted / 3, floor));
        vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn, quoted / 3);

        uint256 gasBefore = gasleft();
        vm.prank(operator);
        uint256 out = vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn, minOut);
        console.log("swapV3 gas (2 hops)", gasBefore - gasleft());
        assertGe(out, minOut);
    }

    function test_bsc_realPoolOfSamePairButNotAllowlisted_reverts() public {
        // Same tokens, other fee tier, plenty of liquidity: still off limits until the owner approves it.
        bytes memory path = abi.encodePacked(USDT, uint24(500), CAKE);
        for (uint256 i; i < 2; ++i) {
            address router = i == 0 ? PANCAKE_V3_SWAP_ROUTER : PANCAKE_SMART_ROUTER;
            vm.prank(operator);
            vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, POOL_USDT_CAKE_500_UNLISTED));
            vault.swapV3(router, path, 1_000e18, 1);
        }

        address[] memory pools = new address[](1);
        pools[0] = POOL_USDT_CAKE_500_UNLISTED;
        vm.prank(owner);
        vault.setPools(pools, true);
        // A small trade: this pool is much thinner than the 0.25% one, 1000 USDT would move its price by several percent.
        (, uint256 floor) = vault.quoteV3(PANCAKE_V3_SWAP_ROUTER, path, 20e18);
        vm.prank(operator);
        uint256 out = vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, 20e18, floor);
        assertGe(out, floor);
    }

    function test_bsc_hopThroughUnlistedTokenRejected() public {
        // Same route, but the owner never allowed WBNB as a hop.
        DiversifyVault.TokenConfig[] memory cfg = new DiversifyVault.TokenConfig[](1);
        cfg[0] = _cfg(WBNB, 0, 0, false, false, false);
        vm.prank(owner);
        vault.setTokenPolicies(cfg);
        bytes memory path = abi.encodePacked(USDT, FEE_USDT_WBNB, WBNB, FEE_WBNB_CAKE, CAKE);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.HopTokenNotAllowed.selector, WBNB));
        vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, 1_000e18, 1);
    }

    function test_bsc_forwardAndWithdrawAfterRealSwap() public {
        Market memory m = _market(PANCAKE_V3_SWAP_ROUTER);
        bytes memory path = _onePool(m);
        uint256 quoted = _quote(m, path);
        vm.prank(operator);
        vault.swapV3(m.router, path, m.amountIn, (quoted * 9_950) / 10_000);
        _forwardAndWithdraw(vault, CAKE);
    }

    function test_bsc_serviceFeeAndGasRefundOnRealSwap() public {
        DiversifyVault.InitParams memory p;
        p.operator = operator;
        p.wrappedNative = WBNB;
        p.feeBps = 50;
        p.feeRecipient = feeRecipient;
        p.maxSlippageBps = 300;
        p.twapWindow = 300;
        p.gasRefundCapPerTx = 0.01 ether;
        p.gasRefundCapPerDay = 0.02 ether;
        p.tokens = new DiversifyVault.TokenConfig[](2);
        p.tokens[0] = _cfg(USDT, 20_000e18, 100_000e18, true, false, false);
        p.tokens[1] = _cfg(CAKE, 0, 0, false, true, false);
        p.routers = new DiversifyVault.RouterConfig[](1);
        p.routers[0] = DiversifyVault.RouterConfig(PANCAKE_V3_SWAP_ROUTER, DiversifyVault.RouterKind.V3Classic);
        p.pools = new address[](1);
        p.pools[0] = POOL_USDT_CAKE_2500;
        DiversifyVault v = _create(p, bytes32("bsc-fee"));
        deal(USDT, address(v), 10_000e18);
        vm.deal(address(v), 1 ether);

        Market memory m = _market(PANCAKE_V3_SWAP_ROUTER);
        bytes memory path = _onePool(m);
        uint256 net = m.amountIn - (m.amountIn * 50) / 10_000;
        uint256 quoted;
        (quoted,,,) = IQuoterV2(PANCAKE_V3_QUOTER).quoteExactInput(path, net);

        vm.txGasPrice(0.05 gwei);
        uint256 opBefore = operator.balance;
        vm.prank(operator);
        v.swapV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn, (quoted * 9_950) / 10_000);

        assertEq(IERC20(USDT).balanceOf(feeRecipient), 5e18, "0.5% fee");
        uint256 refund = operator.balance - opBefore;
        assertGt(refund, 0);
        assertLe(refund, 0.01 ether);
        console.log("gas refund (wei) at 0.05 gwei", refund);
    }

    function test_bsc_gasOverheadVersusBareRouterCall() public {
        Market memory m = _market(PANCAKE_V3_SWAP_ROUTER);
        bytes memory path = _onePool(m);
        uint256 quoted = _quote(m, path);
        uint256 minOut = (quoted * 9_950) / 10_000;

        address trader = makeAddr("trader");
        deal(USDT, trader, m.amountIn);
        vm.startPrank(trader);
        IERC20(USDT).approve(PANCAKE_V3_SWAP_ROUTER, m.amountIn);
        uint256 g0 = gasleft();
        ISwapRouterClassic(PANCAKE_V3_SWAP_ROUTER)
            .exactInput(
                ISwapRouterClassic.ExactInputParams({
                    path: path,
                    recipient: trader,
                    deadline: block.timestamp,
                    amountIn: m.amountIn,
                    amountOutMinimum: minOut
                })
            );
        uint256 bare = g0 - gasleft();
        vm.stopPrank();

        vm.prank(operator);
        uint256 g1 = gasleft();
        vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn, minOut);
        uint256 viaVault = g1 - gasleft();
        // Same day, same vault: storage slots are warm and non-zero now (a later swap of the day).
        vm.prank(operator);
        uint256 g2 = gasleft();
        vault.swapV3(PANCAKE_V3_SWAP_ROUTER, path, m.amountIn, minOut);
        uint256 viaVaultAgain = g2 - gasleft();
        console.log("bare router exactInput gas   ", bare);
        console.log("vault swapV3 gas, first swap ", viaVault);
        console.log("vault swapV3 gas, second swap", viaVaultAgain);
        console.log("vault overhead, first swap   ", viaVault - bare);
    }

    function test_bsc_tickMathMatchesLivePools() public {
        _checkTickMath(0x7f51c8AaA6B0599aBd16674e2b17FEc7a9f674A1); // USDT/CAKE 0.25%
        _checkTickMath(0x36696169C63e42cd08ce11f5deeBbCeBae652050); // USDT/WBNB 0.05%
        _checkTickMath(0x133B3D95bAD5405d14d53473671200e9342896BF); // WBNB/CAKE 0.25%
    }
}

contract DiversifyVaultForkEthTest is ForkBase {
    // dexes.ts, chain "ethereum"
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant UNI_SWAP_ROUTER02 = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    address internal constant UNI_V3_QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
    address internal constant UNI_V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;

    address internal constant POOL_USDC_WETH_500 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant POOL_USDC_WETH_3000_UNLISTED = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;

    uint24 internal constant FEE_USDC_WETH = 500;

    function setUp() public {
        _forkOrSkip("FORK_ETH_RPC", "FORK_ETH_BLOCK");

        DiversifyVault.InitParams memory p;
        p.operator = operator;
        p.wrappedNative = WETH;
        p.maxSlippageBps = 300;
        p.twapWindow = 600;
        p.tokens = new DiversifyVault.TokenConfig[](2);
        p.tokens[0] = _cfg(USDC, 50_000e6, 200_000e6, true, false, false);
        p.tokens[1] = _cfg(WETH, 0, 0, false, true, false);
        p.routers = new DiversifyVault.RouterConfig[](1);
        p.routers[0] = DiversifyVault.RouterConfig(UNI_SWAP_ROUTER02, DiversifyVault.RouterKind.V3Router02);
        p.pools = new address[](1);
        p.pools[0] = POOL_USDC_WETH_500;
        vault = _create(p, bytes32("eth"));
        deal(USDC, address(vault), 100_000e6);
    }

    function _market() internal pure returns (Market memory) {
        return Market({
            tokenIn: USDC,
            tokenOut: WETH,
            router: UNI_SWAP_ROUTER02,
            quoter: UNI_V3_QUOTER,
            fee: FEE_USDC_WETH,
            amountIn: 10_000e6
        });
    }

    function test_eth_routerFactoryMatchesDexesTs() public view {
        (, address f) = vault.routerInfo(UNI_SWAP_ROUTER02);
        assertEq(f, UNI_V3_FACTORY);
    }

    function test_eth_usdcToWeth_uniswapRouter02_guardAndSwap() public {
        _swapAndGuard(_market(), vault);
    }

    function test_eth_forwardAndWithdrawAfterRealSwap() public {
        Market memory m = _market();
        bytes memory path = _onePool(m);
        uint256 quoted = _quote(m, path);
        vm.prank(operator);
        vault.swapV3(m.router, path, m.amountIn, (quoted * 9_950) / 10_000);
        _forwardAndWithdraw(vault, WETH);
    }

    function test_eth_realPoolOfSamePairButNotAllowlisted_reverts() public {
        bytes memory path = abi.encodePacked(USDC, uint24(3000), WETH);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.PoolNotAllowed.selector, POOL_USDC_WETH_3000_UNLISTED));
        vault.swapV3(UNI_SWAP_ROUTER02, path, 10_000e6, 1);
    }

    function test_eth_perTradeAndDayCapsOnRealToken() public {
        Market memory m = _market();
        bytes memory path = _onePool(m);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(DiversifyVault.ExceedsMaxPerTrade.selector, 50_001e6, 50_000e6));
        vault.swapV3(m.router, path, 50_001e6, 0);
    }

    function test_eth_tickMathMatchesLivePools() public {
        _checkTickMath(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640); // USDC/WETH 0.05%
        _checkTickMath(0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8); // USDC/WETH 0.3%
        _checkTickMath(0x3416cF6C708Da44DB2624D63ea0AAef7113527C6); // USDC/USDT 0.01%
    }
}
