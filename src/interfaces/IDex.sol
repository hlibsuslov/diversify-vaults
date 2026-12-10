// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal external interfaces the vault talks to. Only the calls the vault makes are declared.

interface IWrappedNative {
    function deposit() external payable;
}

/// @dev UniswapV3Factory and PancakeV3Factory share this getter.
interface IV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @dev UniswapV3Pool and PancakeV3Pool share this oracle getter.
interface IV3Pool {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @dev V3 routers (SwapRouter, SwapRouter02, PancakeSwap SmartRouter) expose their V3 factory as `factory()`.
interface IRouterFactory {
    function factory() external view returns (address);
}

/// @dev Uniswap SwapRouter02 and PancakeSwap SmartRouter: `exactInput` struct without a deadline.
interface ISwapRouter02 {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

/// @dev Classic Uniswap V3 SwapRouter and PancakeSwap V3 SwapRouter: the struct carries a deadline.
interface ISwapRouterClassic {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

/// @dev Uniswap V2 Router02 and PancakeSwap V2 router.
interface IV2Router {
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}
