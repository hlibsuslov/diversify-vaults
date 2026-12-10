// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @dev Plain mintable token.
contract MockERC20 is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Burns `feeBps` of every transfer (the receiver gets less than the sender sends).
contract MockFeeToken is MockERC20 {
    uint256 public feeBps;

    constructor(uint256 feeBps_) MockERC20("Fee Token", "FEE", 18) {
        feeBps = feeBps_;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = (value * feeBps) / 10_000;
        super._update(from, address(0), fee);
        super._update(from, to, value - fee);
    }
}

/// @dev USDT on Ethereum: transfer/transferFrom/approve return nothing, and approve reverts when changing a non-zero
/// allowance to another non-zero value.
contract MockUSDT {
    string public constant name = "Tether USD";
    string public constant symbol = "USDT";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        require(amount == 0 || allowance[msg.sender][spender] == 0, "USDT: approve non-zero");
        allowance[msg.sender][spender] = amount;
    }
}

/// @dev WETH9 style wrapper.
contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @dev A wrapped-native that mints `mintBps` of what it was paid (0 = takes the coin and mints nothing).
contract MockBadWETH is ERC20 {
    uint256 public mintBps;

    constructor(uint256 mintBps_) ERC20("Bad Wrapped", "BWETH") {
        mintBps = mintBps_;
    }

    function deposit() external payable {
        _mint(msg.sender, (msg.value * mintBps) / 10_000);
    }
}

contract MockV3Pool {
    int56 public tickCumulativeDelta;
    bool public broken;
    /// @dev When non-zero, observe() reverts unless called with exactly this window.
    uint32 public expectedWindow;

    /// @dev Mean tick over the window = delta / window (rounded towards negative infinity by the caller).
    function setTickCumulativeDelta(int56 delta) external {
        tickCumulativeDelta = delta;
    }

    function setTick(int24 tick, uint32 window) external {
        tickCumulativeDelta = int56(tick) * int56(uint56(window));
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function setExpectedWindow(uint32 w) external {
        expectedWindow = w;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory cumulatives, uint160[] memory spl)
    {
        require(!broken, "OLD");
        require(secondsAgos.length == 2 && secondsAgos[1] == 0, "bad secondsAgos");
        require(expectedWindow == 0 || secondsAgos[0] == expectedWindow, "unexpected window");
        cumulatives = new int56[](2);
        cumulatives[1] = tickCumulativeDelta;
        spl = new uint160[](2);
    }
}

contract MockV3Factory {
    mapping(address => mapping(address => mapping(uint24 => address))) private _pools;

    function setPool(address a, address b, uint24 fee, address pool) external {
        _pools[a][b][fee] = pool;
        _pools[b][a][fee] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        return _pools[a][b][fee];
    }
}

/// @dev Router that supports both V3 `exactInput` struct shapes. Pays the output from its own inventory (so
/// fee-on-transfer output tokens charge their fee) at `rateBps` of the pulled input.
contract MockV3Router {
    using SafeERC20 for IERC20;

    struct Params02 {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    struct ParamsClassic {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    address public factory;
    uint256 public rateBps = 9970;
    /// @dev Share of `amountIn` the router actually pulls (partial fill leaves allowance behind).
    uint256 public pullBps = 10_000;
    address public recipientOverride;

    uint256 public lastAmountIn;
    uint256 public lastDeadline;
    address public lastRecipient;
    uint256 public lastMinOut;
    uint256 public calls;

    constructor(address factory_) {
        factory = factory_;
    }

    function setRateBps(uint256 r) external {
        rateBps = r;
    }

    function setPullBps(uint256 p) external {
        pullBps = p;
    }

    function setRecipientOverride(address r) external {
        recipientOverride = r;
    }

    function exactInput(Params02 calldata p) external payable returns (uint256) {
        return _swap(p.path, p.recipient, 0, p.amountIn, p.amountOutMinimum);
    }

    function exactInput(ParamsClassic calldata p) external payable returns (uint256) {
        require(p.deadline >= block.timestamp, "Transaction too old");
        return _swap(p.path, p.recipient, p.deadline, p.amountIn, p.amountOutMinimum);
    }

    function _swap(bytes calldata path, address recipient, uint256 deadline, uint256 amountIn, uint256 minOut)
        private
        returns (uint256 out)
    {
        address tokenIn = address(bytes20(path[0:20]));
        address tokenOut = address(bytes20(path[path.length - 20:path.length]));
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), (amountIn * pullBps) / 10_000);
        out = (amountIn * rateBps) / 10_000;
        require(out >= minOut, "Too little received");
        lastAmountIn = amountIn;
        lastDeadline = deadline;
        lastRecipient = recipient;
        lastMinOut = minOut;
        ++calls;
        IERC20(tokenOut).safeTransfer(recipientOverride == address(0) ? recipient : recipientOverride, out);
    }
}

contract MockV2Router {
    using SafeERC20 for IERC20;

    uint256 public rateBps = 9970;
    uint256 public lastAmountIn;
    uint256 public lastDeadline;

    function setRateBps(uint256 r) external {
        rateBps = r;
    }

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external {
        require(deadline >= block.timestamp, "EXPIRED");
        IERC20(path[0]).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 out = (amountIn * rateBps) / 10_000;
        require(out >= amountOutMin, "INSUFFICIENT_OUTPUT_AMOUNT");
        lastAmountIn = amountIn;
        lastDeadline = deadline;
        IERC20(path[path.length - 1]).safeTransfer(to, out);
    }
}
