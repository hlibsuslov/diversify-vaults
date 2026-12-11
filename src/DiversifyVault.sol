// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {
    IRouterFactory,
    ISwapRouter02,
    ISwapRouterClassic,
    IV2Router,
    IV3Factory,
    IV3Pool,
    IWrappedNative
} from "./interfaces/IDex.sol";
import {TickMath} from "./libraries/TickMath.sol";

/// @title DiversifyVault
/// @notice Non-custodial vault owned by one wallet. A hosted service holds only the OPERATOR key; everything the
/// operator can do is bounded by an on-chain policy that only the owner can change.
///
/// The operator CAN: wrap native coin, swap allowed input tokens into allowed output tokens through allowed routers
/// (per-trade and per-day caps, on-chain TWAP guard on the minimum output), forward allowed output tokens to the
/// owner or to owner-registered destinations, and collect a bounded native gas refund.
/// The operator CANNOT: withdraw, send funds anywhere else, call arbitrary contracts, touch the policy, or unpause.
///
/// Price protection: every V3 hop must cross a pool the owner allowlisted (`allowedPool`) and the minimum output must
/// pass a TWAP floor computed from that pool's oracle. The owner chooses the pools, so an operator cannot route through
/// a thin or self-seeded pool whose TWAP it controls. Choose deep pools and a window of 30 minutes or more.
///
/// Documented limits: the daily caps use UTC calendar-day buckets, so up to twice a cap can move within 24 hours across
/// midnight. The gas refund is an estimate (gas used since entry plus 21000 plus 16 gas for every calldata byte, times
/// `tx.gasprice`), bounded by the owner's caps.
///
/// One vault is an EIP-1167 clone of the implementation held by `DiversifyVaultFactory`. No proxy upgrades, no admin
/// keys: the only privileged account is the owner (two-step transfer, renouncing disabled).
contract DiversifyVault is Ownable2Step, Pausable, ReentrancyGuard, Initializable {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    /// @dev None: not allowed. V3Router02: Uniswap SwapRouter02 / PancakeSwap SmartRouter (`exactInput` struct without
    /// deadline). V3Classic: Uniswap SwapRouter / PancakeSwap V3 SwapRouter (struct with deadline). V2: Uniswap V2
    /// Router02 style, `swapExactTokensForTokensSupportingFeeOnTransferTokens`.
    enum RouterKind {
        None,
        V3Router02,
        V3Classic,
        V2
    }

    /// @param maxPerTrade Largest single swap input (token units, gross of the service fee). 0 = nothing may be spent.
    /// @param maxPerDay Largest total input per UTC calendar day. 0 = nothing may be spent.
    /// @param allowIn Token may be spent as the first token of a swap.
    /// @param allowOut Token may be bought (last token of a swap) and forwarded.
    /// @param allowHop Token may appear in the middle of a route. Tokens with allowIn or allowOut may as well.
    struct TokenPolicy {
        uint128 maxPerTrade;
        uint128 maxPerDay;
        bool allowIn;
        bool allowOut;
        bool allowHop;
    }

    struct TokenConfig {
        address token;
        TokenPolicy policy;
    }

    struct RouterConfig {
        address router;
        RouterKind kind;
    }

    struct RouterInfo {
        RouterKind kind;
        /// @dev V3 kinds only: the factory the router reports, used to find each hop's pool for the TWAP guard.
        address factory;
    }

    /// @dev Everything the owner fixes when the vault is created. `wrappedNative`, `feeBps` and `feeRecipient` can
    /// never change afterwards.
    struct InitParams {
        address operator;
        address guardian;
        address wrappedNative;
        address feeRecipient;
        uint16 feeBps;
        uint16 maxSlippageBps;
        uint32 twapWindow;
        bool allowUncheckedRoutes;
        uint128 gasRefundCapPerTx;
        uint128 gasRefundCapPerDay;
        TokenConfig[] tokens;
        RouterConfig[] routers;
        address[] destinations;
        address[] pools;
    }

    struct DayUsage {
        uint64 day;
        uint128 spent;
    }

    /// @dev Checked, already-charged swap in flight (memory only).
    struct Swap {
        address router;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 fee;
        uint256 minOut;
        bool classic;
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Hard cap on the service fee, taken from each swap input. Cannot be changed.
    uint16 public constant MAX_FEE_BPS = 100;
    uint16 internal constant BPS = 10_000;
    uint32 public constant MIN_TWAP_WINDOW = 60;
    /// @notice Most pools (or V2 pairs) one route may cross.
    uint256 public constant MAX_HOPS = 4;
    uint256 internal constant POOL_FEE_DENOMINATOR = 1_000_000;
    // V3 path = token (20 bytes) + n * (fee (3 bytes) + token (20 bytes)).
    uint256 internal constant ADDR_SIZE = 20;
    uint256 internal constant HOP_SIZE = 23;
    // Gas that is paid by the transaction but happens outside the function body: intrinsic gas plus calldata.
    uint256 internal constant REFUND_BASE_GAS = 21_000;
    uint256 internal constant REFUND_GAS_PER_CALLDATA_BYTE = 16;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    address public operator;
    address public guardian;
    address public wrappedNative;
    address public feeRecipient;
    uint16 public feeBps;
    uint16 public maxSlippageBps;
    uint32 public twapWindow;
    /// @notice DANGER: when true the operator may use `swapV2`, which has NO price floor (V2 pairs have no TWAP) and is
    /// bounded only by the operator's own `minOut`, the caps and the token lists. Production vaults must keep this
    /// false; the hosted service always creates vaults with it off.
    bool public allowUncheckedRoutes;
    uint128 public gasRefundCapPerTx;
    uint128 public gasRefundCapPerDay;

    mapping(address token => TokenPolicy) public tokenPolicy;
    mapping(address router => RouterInfo) public routerInfo;
    mapping(address destination => bool) public isDestination;
    /// @notice V3 pools a swap may cross. Without this the operator could pick a thin or attacker-seeded pool (any
    /// fee tier the factory knows) whose TWAP it can move, and the TWAP floor would approve a bad price.
    mapping(address pool => bool) public allowedPool;

    mapping(address token => DayUsage) private _spentToday;
    DayUsage private _gasRefundedToday;

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event VaultInitialized(
        address indexed owner,
        address indexed operator,
        address guardian,
        address wrappedNative,
        address feeRecipient,
        uint16 feeBps
    );
    event NativeReceived(address indexed from, uint256 amount);

    event OperatorSet(address indexed previousOperator, address indexed newOperator);
    event GuardianSet(address indexed previousGuardian, address indexed newGuardian);
    event TokenPolicySet(
        address indexed token, bool allowIn, bool allowOut, bool allowHop, uint128 maxPerTrade, uint128 maxPerDay
    );
    event RouterSet(address indexed router, RouterKind kind, address factory);
    event DestinationSet(address indexed destination, bool allowed);
    event PoolSet(address indexed pool, bool allowed);
    event MaxSlippageSet(uint16 maxSlippageBps);
    event TwapWindowSet(uint32 twapWindow);
    event AllowUncheckedRoutesSet(bool allowed);
    event GasRefundCapsSet(uint128 capPerTx, uint128 capPerDay);

    event NativeWrapped(uint256 amount);
    event Swapped(
        address indexed router,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 feeAmount,
        uint256 amountOut
    );
    event Forwarded(address indexed token, address indexed to, uint256 amount);
    event GasRefunded(address indexed operator, uint256 amount);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event NativeWithdrawn(address indexed to, uint256 amount);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    error NotOperator();
    error NotOwnerOrGuardian();
    error RenounceDisabled();
    error ZeroAddress();
    error NotAContract(address account);
    error WrapMismatch(uint256 expected, uint256 received);
    error PoolNotAllowed(address pool);
    error ZeroAmount();
    error InvalidFee();
    error InvalidSlippage();
    error InvalidTwapWindow();
    error InvalidRouter(address router);
    error InvalidPath();
    error SameToken();
    error RouterNotAllowed(address router);
    error UncheckedRoutesDisabled();
    error TokenInNotAllowed(address token);
    error TokenOutNotAllowed(address token);
    error HopTokenNotAllowed(address token);
    error DestinationNotAllowed(address to);
    error ExceedsMaxPerTrade(uint256 amount, uint256 cap);
    error ExceedsMaxPerDay(uint256 amount, uint256 remaining);
    error PoolNotFound(address tokenA, address tokenB, uint24 fee);
    error OracleUnavailable(address pool);
    error MinOutBelowTwapFloor(uint256 minOut, uint256 floor);
    error InsufficientOutput(uint256 received, uint256 minOut);
    error GasRefundFailed();
    error NativeTransferFailed();

    /*//////////////////////////////////////////////////////////////
                               MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier onlyOperator() {
        if (msg.sender != operator || msg.sender == address(0)) revert NotOperator();
        _;
    }

    /*//////////////////////////////////////////////////////////////
                              INITIALIZATION
    //////////////////////////////////////////////////////////////*/

    /// @dev Locks the implementation: it can never be initialized and is owned by a dead address.
    constructor() Ownable(address(0xdead)) {
        _disableInitializers();
    }

    /// @notice Sets owner and policy once. Called by the factory in the same transaction that creates the clone.
    function initialize(address owner_, InitParams calldata p) external initializer {
        if (owner_ == address(0) || p.wrappedNative == address(0)) revert ZeroAddress();
        if (p.wrappedNative.code.length == 0) revert NotAContract(p.wrappedNative);
        if (p.feeBps > MAX_FEE_BPS || (p.feeBps != 0 && p.feeRecipient == address(0))) revert InvalidFee();
        if (p.maxSlippageBps > BPS) revert InvalidSlippage();
        if (p.twapWindow < MIN_TWAP_WINDOW) revert InvalidTwapWindow();

        _transferOwnership(owner_);
        operator = p.operator;
        guardian = p.guardian;
        wrappedNative = p.wrappedNative;
        feeRecipient = p.feeRecipient;
        feeBps = p.feeBps;
        maxSlippageBps = p.maxSlippageBps;
        twapWindow = p.twapWindow;
        allowUncheckedRoutes = p.allowUncheckedRoutes;
        gasRefundCapPerTx = p.gasRefundCapPerTx;
        gasRefundCapPerDay = p.gasRefundCapPerDay;

        for (uint256 i; i < p.tokens.length; ++i) {
            _setTokenPolicy(p.tokens[i].token, p.tokens[i].policy);
        }
        for (uint256 i; i < p.routers.length; ++i) {
            _setRouter(p.routers[i].router, p.routers[i].kind);
        }
        for (uint256 i; i < p.destinations.length; ++i) {
            _setDestination(p.destinations[i], true);
        }
        for (uint256 i; i < p.pools.length; ++i) {
            _setPool(p.pools[i], true);
        }

        emit VaultInitialized(owner_, p.operator, p.guardian, p.wrappedNative, p.feeRecipient, p.feeBps);
        emit OperatorSet(address(0), p.operator);
        emit GuardianSet(address(0), p.guardian);
        emit MaxSlippageSet(p.maxSlippageBps);
        emit TwapWindowSet(p.twapWindow);
        emit AllowUncheckedRoutesSet(p.allowUncheckedRoutes);
        emit GasRefundCapsSet(p.gasRefundCapPerTx, p.gasRefundCapPerDay);
    }

    /// @notice Native deposits are accepted from anyone. Send with `call`: EIP-1167 clones need more than the 2300 gas
    /// of `transfer`/`send`.
    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    /*//////////////////////////////////////////////////////////////
                            OPERATOR ACTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Turns native coin held by the vault into the wrapped token (WETH / WBNB) fixed at initialization. The
    /// wrapped balance must grow by exactly `amount`.
    function wrapNative(uint256 amount) external nonReentrant onlyOperator whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        IERC20 wrapped = IERC20(wrappedNative);
        uint256 balanceBefore = wrapped.balanceOf(address(this));
        IWrappedNative(address(wrapped)).deposit{value: amount}();
        uint256 received = wrapped.balanceOf(address(this)) - balanceBefore;
        if (received != amount) revert WrapMismatch(amount, received);
        emit NativeWrapped(amount);
    }

    /// @notice Swaps `amountIn` of the path's first token for its last token through a V3-style router. `path` is the
    /// Uniswap V3 packed path (token, fee, token, ...). `minOut` is enforced twice: it must not be below the TWAP-based
    /// floor (see `quoteV3`), and the vault's balance of the output token must grow by at least `minOut`.
    function swapV3(address router, bytes calldata path, uint256 amountIn, uint256 minOut)
        external
        nonReentrant
        onlyOperator
        whenNotPaused
        returns (uint256 amountOut)
    {
        uint256 gasStart = gasleft();
        Swap memory s = _prepareV3(router, path, amountIn, minOut);

        uint256 balanceBefore = IERC20(s.tokenOut).balanceOf(address(this));
        IERC20(s.tokenIn).forceApprove(router, s.amountIn - s.fee);
        if (s.classic) {
            ISwapRouterClassic(router)
                .exactInput(
                    ISwapRouterClassic.ExactInputParams({
                        path: path,
                        recipient: address(this),
                        deadline: block.timestamp,
                        amountIn: s.amountIn - s.fee,
                        amountOutMinimum: minOut
                    })
                );
        } else {
            ISwapRouter02(router)
                .exactInput(
                    ISwapRouter02.ExactInputParams({
                        path: path, recipient: address(this), amountIn: s.amountIn - s.fee, amountOutMinimum: minOut
                    })
                );
        }
        amountOut = _settle(s, balanceBefore);
        _refundGas(gasStart);
    }

    /// @notice Swaps through a Uniswap V2 style router. V2 pairs have no usable on-chain TWAP, so there is NO price
    /// floor: `minOut` is whatever the operator passes (only non-zero). Disabled unless the owner set
    /// `allowUncheckedRoutes`, which production vaults must leave false.
    function swapV2(address router, address[] calldata path, uint256 amountIn, uint256 minOut)
        external
        nonReentrant
        onlyOperator
        whenNotPaused
        returns (uint256 amountOut)
    {
        uint256 gasStart = gasleft();
        Swap memory s = _prepareV2(router, path, amountIn, minOut);

        uint256 balanceBefore = IERC20(s.tokenOut).balanceOf(address(this));
        IERC20(s.tokenIn).forceApprove(router, s.amountIn - s.fee);
        IV2Router(router)
            .swapExactTokensForTokensSupportingFeeOnTransferTokens(
                s.amountIn - s.fee, minOut, path, address(this), block.timestamp
            );
        amountOut = _settle(s, balanceBefore);
        _refundGas(gasStart);
    }

    /// @notice Sends bought tokens (allowOut) to the owner or to a destination the owner registered. Nothing else.
    function forward(address token, uint256 amount, address to) external nonReentrant onlyOperator whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        if (to != owner() && !isDestination[to]) revert DestinationNotAllowed(to);
        if (!tokenPolicy[token].allowOut) revert TokenOutNotAllowed(token);
        IERC20(token).safeTransfer(to, amount);
        emit Forwarded(token, to, amount);
    }

    /*//////////////////////////////////////////////////////////////
                              OWNER: FUNDS
    //////////////////////////////////////////////////////////////*/

    /// @notice Owner can always take any token out, to any address, even while paused.
    function withdraw(address token, uint256 amount, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit Withdrawn(token, to, amount);
    }

    function withdrawNative(uint256 amount, address to) external nonReentrant onlyOwner {
        _sendNative(to, amount);
    }

    /// @notice Sends the whole balance of every listed token and all native coin to `to`.
    function withdrawAll(address[] calldata tokens, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        for (uint256 i; i < tokens.length; ++i) {
            uint256 balance = IERC20(tokens[i]).balanceOf(address(this));
            if (balance == 0) continue;
            IERC20(tokens[i]).safeTransfer(to, balance);
            emit Withdrawn(tokens[i], to, balance);
        }
        uint256 native = address(this).balance;
        if (native != 0) _sendNative(to, native);
    }

    /*//////////////////////////////////////////////////////////////
                              OWNER: POLICY
    //////////////////////////////////////////////////////////////*/

    /// @notice Sets or revokes the single operator. `address(0)` revokes.
    function setOperator(address newOperator) external onlyOwner {
        emit OperatorSet(operator, newOperator);
        operator = newOperator;
    }

    /// @notice The guardian may only pause. `address(0)` removes it.
    function setGuardian(address newGuardian) external onlyOwner {
        emit GuardianSet(guardian, newGuardian);
        guardian = newGuardian;
    }

    /// @notice Batch setter for basket changes: replaces the policy of every listed token in one transaction.
    /// A token with all flags false is effectively removed.
    function setTokenPolicies(TokenConfig[] calldata configs) external onlyOwner {
        for (uint256 i; i < configs.length; ++i) {
            _setTokenPolicy(configs[i].token, configs[i].policy);
        }
    }

    /// @notice Allows a router with the given kind; `RouterKind.None` removes it. V3 kinds read the router's
    /// `factory()` once, here, to locate pools for the TWAP guard.
    function setRouter(address router, RouterKind kind) external onlyOwner {
        _setRouter(router, kind);
    }

    function setDestination(address destination, bool allowed) external onlyOwner {
        _setDestination(destination, allowed);
    }

    /// @notice Batch allow or revoke V3 pools. Every hop of a `swapV3` route must cross an allowed pool.
    function setPools(address[] calldata pools, bool allowed) external onlyOwner {
        for (uint256 i; i < pools.length; ++i) {
            _setPool(pools[i], allowed);
        }
    }

    function setMaxSlippageBps(uint16 newMaxSlippageBps) external onlyOwner {
        if (newMaxSlippageBps > BPS) revert InvalidSlippage();
        maxSlippageBps = newMaxSlippageBps;
        emit MaxSlippageSet(newMaxSlippageBps);
    }

    function setTwapWindow(uint32 newTwapWindow) external onlyOwner {
        if (newTwapWindow < MIN_TWAP_WINDOW) revert InvalidTwapWindow();
        twapWindow = newTwapWindow;
        emit TwapWindowSet(newTwapWindow);
    }

    /// @notice DANGER: enabling this lets the operator trade through V2 routers with no price floor. Keep it false.
    function setAllowUncheckedRoutes(bool allowed) external onlyOwner {
        allowUncheckedRoutes = allowed;
        emit AllowUncheckedRoutesSet(allowed);
    }

    function setGasRefundCaps(uint128 capPerTx, uint128 capPerDay) external onlyOwner {
        gasRefundCapPerTx = capPerTx;
        gasRefundCapPerDay = capPerDay;
        emit GasRefundCapsSet(capPerTx, capPerDay);
    }

    /// @notice Owner or guardian can pause; only the owner can unpause. The operator can do neither.
    function pause() external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotOwnerOrGuardian();
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @dev Disabled: a vault without an owner could never be withdrawn from.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /*//////////////////////////////////////////////////////////////
                                  VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Input already spent today (UTC calendar day) for `token`.
    function spentToday(address token) external view returns (uint256) {
        DayUsage memory usage = _spentToday[token];
        return usage.day == _today() ? usage.spent : 0;
    }

    /// @notice Native coin already refunded to the operator today (UTC calendar day).
    function gasRefundedToday() external view returns (uint256) {
        DayUsage memory usage = _gasRefundedToday;
        return usage.day == _today() ? usage.spent : 0;
    }

    /// @notice What `swapV3` would require for a given gross `amountIn`: the TWAP-implied output (pool fees included)
    /// and the lowest `minOut` the vault accepts, `expectedOut * (10000 - maxSlippageBps) / 10000` rounded up.
    function quoteV3(address router, bytes calldata path, uint256 amountIn)
        external
        view
        returns (uint256 expectedOut, uint256 minOutFloor)
    {
        RouterInfo memory info = routerInfo[router];
        if (info.kind != RouterKind.V3Router02 && info.kind != RouterKind.V3Classic) revert RouterNotAllowed(router);
        uint256 len = path.length;
        if (len < ADDR_SIZE + HOP_SIZE || (len - ADDR_SIZE) % HOP_SIZE != 0) revert InvalidPath();
        uint256 hops = (len - ADDR_SIZE) / HOP_SIZE;
        if (hops > MAX_HOPS) revert InvalidPath();
        expectedOut = _twapExpectedOut(info.factory, path, hops, amountIn - _feeOf(amountIn));
        minOutFloor = _floorOf(expectedOut);
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNALS
    //////////////////////////////////////////////////////////////*/

    function _setTokenPolicy(address token, TokenPolicy calldata policy) private {
        if (token == address(0)) revert ZeroAddress();
        tokenPolicy[token] = policy;
        emit TokenPolicySet(
            token, policy.allowIn, policy.allowOut, policy.allowHop, policy.maxPerTrade, policy.maxPerDay
        );
    }

    function _setRouter(address router, RouterKind kind) private {
        if (router == address(0)) revert ZeroAddress();
        address factory_;
        if (kind == RouterKind.V3Router02 || kind == RouterKind.V3Classic) {
            try IRouterFactory(router).factory() returns (address f) {
                factory_ = f;
            } catch {
                revert InvalidRouter(router);
            }
            if (factory_ == address(0)) revert InvalidRouter(router);
        }
        routerInfo[router] = RouterInfo({kind: kind, factory: factory_});
        emit RouterSet(router, kind, factory_);
    }

    function _setPool(address pool, bool allowed) private {
        if (pool == address(0)) revert ZeroAddress();
        allowedPool[pool] = allowed;
        emit PoolSet(pool, allowed);
    }

    function _setDestination(address destination, bool allowed) private {
        if (destination == address(0)) revert ZeroAddress();
        isDestination[destination] = allowed;
        emit DestinationSet(destination, allowed);
    }

    function _today() private view returns (uint64) {
        return uint64(block.timestamp / 1 days);
    }

    function _feeOf(uint256 amountIn) private view returns (uint256) {
        return (amountIn * feeBps) / BPS;
    }

    function _requireOut(address token) private view {
        if (!tokenPolicy[token].allowOut) revert TokenOutNotAllowed(token);
    }

    function _requireHop(address token) private view {
        TokenPolicy memory p = tokenPolicy[token];
        if (!(p.allowHop || p.allowIn || p.allowOut)) revert HopTokenNotAllowed(token);
    }

    /// @dev Checks caps for `tokenIn`, records the spend (gross amount) and pays the service fee.
    function _spend(address tokenIn, uint256 amountIn, uint256 fee) private {
        if (amountIn == 0) revert ZeroAmount();
        TokenPolicy memory p = tokenPolicy[tokenIn];
        if (!p.allowIn) revert TokenInNotAllowed(tokenIn);
        if (amountIn > p.maxPerTrade) revert ExceedsMaxPerTrade(amountIn, p.maxPerTrade);

        DayUsage storage usage = _spentToday[tokenIn];
        uint64 today = _today();
        uint256 spent = usage.day == today ? usage.spent : 0;
        uint256 remaining = p.maxPerDay > spent ? p.maxPerDay - spent : 0;
        if (amountIn > remaining) revert ExceedsMaxPerDay(amountIn, remaining);
        usage.day = today;
        usage.spent = uint128(spent + amountIn);

        if (fee != 0) IERC20(tokenIn).safeTransfer(feeRecipient, fee);
    }

    /// @dev All checks for a V3 swap, then records the spend and pays the fee. After this the vault only has to
    /// approve, call the router and verify the result.
    function _prepareV3(address router, bytes calldata path, uint256 amountIn, uint256 minOut)
        private
        returns (Swap memory s)
    {
        RouterInfo memory info = routerInfo[router];
        s.classic = info.kind == RouterKind.V3Classic;
        if (!s.classic && info.kind != RouterKind.V3Router02) revert RouterNotAllowed(router);

        uint256 len = path.length;
        if (len < ADDR_SIZE + HOP_SIZE || (len - ADDR_SIZE) % HOP_SIZE != 0) revert InvalidPath();
        uint256 hops = (len - ADDR_SIZE) / HOP_SIZE;
        if (hops > MAX_HOPS) revert InvalidPath();

        s.router = router;
        s.tokenIn = address(bytes20(path[0:ADDR_SIZE]));
        s.tokenOut = address(bytes20(path[len - ADDR_SIZE:len]));
        s.amountIn = amountIn;
        s.fee = _feeOf(amountIn);
        s.minOut = minOut;
        _checkRoute(s.tokenIn, s.tokenOut);
        for (uint256 i = 1; i < hops; ++i) {
            uint256 start = i * HOP_SIZE;
            _requireHop(address(bytes20(path[start:start + ADDR_SIZE])));
        }

        _spend(s.tokenIn, amountIn, s.fee);

        uint256 floor = _floorOf(_twapExpectedOut(info.factory, path, hops, amountIn - s.fee));
        if (minOut < floor) revert MinOutBelowTwapFloor(minOut, floor);
    }

    /// @dev Same as `_prepareV3` for a V2 route. There is no price check here by design.
    function _prepareV2(address router, address[] calldata path, uint256 amountIn, uint256 minOut)
        private
        returns (Swap memory s)
    {
        if (!allowUncheckedRoutes) revert UncheckedRoutesDisabled();
        if (routerInfo[router].kind != RouterKind.V2) revert RouterNotAllowed(router);
        if (minOut == 0) revert ZeroAmount();

        uint256 n = path.length;
        if (n < 2 || n > MAX_HOPS + 1) revert InvalidPath();
        s.router = router;
        s.tokenIn = path[0];
        s.tokenOut = path[n - 1];
        s.amountIn = amountIn;
        s.fee = _feeOf(amountIn);
        s.minOut = minOut;
        _checkRoute(s.tokenIn, s.tokenOut);
        for (uint256 i = 1; i < n - 1; ++i) {
            _requireHop(path[i]);
        }

        _spend(s.tokenIn, amountIn, s.fee);
    }

    function _checkRoute(address tokenIn, address tokenOut) private view {
        if (tokenIn == tokenOut) revert SameToken();
        _requireOut(tokenOut);
    }

    /// @dev Revokes the router's allowance and checks what the vault actually received (fee-on-transfer safe).
    function _settle(Swap memory s, uint256 balanceBefore) private returns (uint256 amountOut) {
        IERC20(s.tokenIn).forceApprove(s.router, 0);
        amountOut = IERC20(s.tokenOut).balanceOf(address(this)) - balanceBefore;
        if (amountOut < s.minOut) revert InsufficientOutput(amountOut, s.minOut);
        emit Swapped(s.router, s.tokenIn, s.tokenOut, s.amountIn, s.fee, amountOut);
    }

    function _floorOf(uint256 expectedOut) private view returns (uint256) {
        return Math.mulDiv(expectedOut, BPS - maxSlippageBps, BPS, Math.Rounding.Ceil);
    }

    /// @dev Walks the route hop by hop: pool = factory.getPool(a, b, fee) which must be owner-allowlisted, mean tick over
    /// `twapWindow`, price at that tick, minus the pool fee. The output of one hop is the input of the next.
    function _twapExpectedOut(address factory_, bytes calldata path, uint256 hops, uint256 amountIn)
        private
        view
        returns (uint256 amount)
    {
        amount = amountIn;
        uint32 window = twapWindow;
        for (uint256 i; i < hops; ++i) {
            uint256 start = i * HOP_SIZE;
            address tokenA = address(bytes20(path[start:start + ADDR_SIZE]));
            uint24 fee = uint24(bytes3(path[start + ADDR_SIZE:start + ADDR_SIZE + 3]));
            address tokenB = address(bytes20(path[start + HOP_SIZE:start + HOP_SIZE + ADDR_SIZE]));

            address pool = IV3Factory(factory_).getPool(tokenA, tokenB, fee);
            if (pool == address(0)) revert PoolNotFound(tokenA, tokenB, fee);
            if (!allowedPool[pool]) revert PoolNotAllowed(pool);

            amount = _quoteAtTick(_meanTick(pool, window), amount, tokenA, tokenB);
            amount = Math.mulDiv(amount, POOL_FEE_DENOMINATOR - fee, POOL_FEE_DENOMINATOR);
        }
    }

    /// @dev Arithmetic mean tick over the last `window` seconds, rounded towards negative infinity. Same method as
    /// Uniswap's OracleLibrary.consult. A pool that has not stored enough history for `window` (observe reverts "OLD"),
    /// or answers nonsense, ends in the clean `OracleUnavailable` error: swaps fail closed.
    function _meanTick(address pool, uint32 window) private view returns (int24) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        // secondsAgos[1] stays 0 (now).
        try IV3Pool(pool).observe(secondsAgos) returns (int56[] memory cumulatives, uint160[] memory) {
            if (cumulatives.length != 2) revert OracleUnavailable(pool);
            int56 delta = cumulatives[1] - cumulatives[0];
            int56 seconds_ = int56(uint56(window));
            int56 mean = delta / seconds_;
            if (delta < 0 && delta % seconds_ != 0) mean--;
            if (mean < TickMath.MIN_TICK || mean > TickMath.MAX_TICK) revert OracleUnavailable(pool);
            return int24(mean);
        } catch {
            revert OracleUnavailable(pool);
        }
    }

    /// @dev Amount of `quoteToken` worth `baseAmount` of `baseToken` at `tick` (price of token1 in token0 =
    /// 1.0001^tick, token0 being the lower address). Same math as Uniswap's OracleLibrary.getQuoteAtTick, using a
    /// 512-bit mulDiv; the branch keeps sqrtPrice^2 from overflowing 256 bits.
    function _quoteAtTick(int24 tick, uint256 baseAmount, address baseToken, address quoteToken)
        private
        pure
        returns (uint256)
    {
        uint256 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(tick);
        bool baseIsToken0 = baseToken < quoteToken;
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 priceX192 = sqrtPriceX96 * sqrtPriceX96;
            return
                baseIsToken0
                    ? Math.mulDiv(priceX192, baseAmount, 1 << 192)
                    : Math.mulDiv(1 << 192, baseAmount, priceX192);
        }
        uint256 priceX128 = Math.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
        return
            baseIsToken0 ? Math.mulDiv(priceX128, baseAmount, 1 << 128) : Math.mulDiv(1 << 128, baseAmount, priceX128);
    }

    /// @dev Pays the operator the gas of this swap, capped per transaction and per UTC day. Gas used is measured from
    /// the start of the function plus the intrinsic and calldata gas; the price is `tx.gasprice`.
    function _refundGas(uint256 gasStart) private {
        uint256 capPerTx = gasRefundCapPerTx;
        if (capPerTx == 0) return;

        uint256 gasUsed = gasStart - gasleft() + REFUND_BASE_GAS + msg.data.length * REFUND_GAS_PER_CALLDATA_BYTE;
        uint256 amount = Math.min(gasUsed * tx.gasprice, capPerTx);

        DayUsage storage usage = _gasRefundedToday;
        uint64 today = _today();
        uint256 refunded = usage.day == today ? usage.spent : 0;
        uint256 capPerDay = gasRefundCapPerDay;
        amount = Math.min(amount, capPerDay > refunded ? capPerDay - refunded : 0);
        amount = Math.min(amount, address(this).balance);
        if (amount == 0) return;

        usage.day = today;
        usage.spent = uint128(refunded + amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert GasRefundFailed();
        emit GasRefunded(msg.sender, amount);
    }

    function _sendNative(address to, uint256 amount) private {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit NativeWithdrawn(to, amount);
    }
}
