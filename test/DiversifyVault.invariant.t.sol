// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {DiversifyVault} from "../src/DiversifyVault.sol";
import {VaultTestBase} from "./VaultTestBase.sol";
import {MockERC20, MockUSDT, MockV3Pool, MockV3Router, MockV2Router} from "./mocks/Mocks.sol";

/// @dev Random sequences of everything the operator (and a stranger) can attempt, plus the owner pausing, price moves
/// and the passage of time. It records what actually happened so the invariants can compare against policy.
contract VaultHandler is Test {
    struct Env {
        DiversifyVault vault;
        address owner;
        address operator;
        address destination;
        address thief;
        address stranger;
        MockERC20 usdc;
        MockERC20 cake;
        MockERC20 mid;
        MockERC20 xyz;
        MockUSDT usdt;
        MockV3Router r02;
        MockV3Router rClassic;
        MockV2Router r2;
        uint24 fee;
        address[] pools; // every pool the digest watches: allowed and unlisted ones
        uint128 capTrade;
        uint128 capDay;
    }

    Env internal e;
    DiversifyVault internal vault;

    /// @dev Something happened that policy forbids. Must stay false.
    bool public violation;
    string public violationReason;
    /// @dev Sum over successful swaps of (net input - TWAP floor): the most value the guard lets a swap lose.
    uint256 public allowedLoss;
    uint256 public successfulSwaps;
    uint256 public successfulForwards;
    uint256 public attemptedOwnerCalls;
    uint256 public initialValue;
    bytes32 public initialDigest;

    address[] internal _seenTargets;
    mapping(uint256 day => mapping(address token => uint256)) internal _spent;

    constructor(Env memory env) {
        e = env;
        vault = env.vault;
        initialValue = ownerSideValue();
        initialDigest = policyDigest();
        _seenTargets.push(env.thief);
        _seenTargets.push(env.stranger);
        _seenTargets.push(env.operator);
    }

    /*//////////////////////////////////////////////////////////////
                              OBSERVATIONS
    //////////////////////////////////////////////////////////////*/

    function seenTargets() external view returns (address[] memory) {
        return _seenTargets;
    }

    /// @dev Tokens valued 1:1 in raw units (the mock routers trade at price 1): everything the owner side holds.
    function ownerSideValue() public view returns (uint256 total) {
        address[4] memory tokens = [address(e.usdc), address(e.usdt), address(e.cake), address(e.mid)];
        address[3] memory holders = [address(vault), e.owner, e.destination];
        for (uint256 t; t < tokens.length; ++t) {
            for (uint256 h; h < holders.length; ++h) {
                total += MockERC20(tokens[t]).balanceOf(holders[h]);
            }
        }
    }

    function policyDigest() public view returns (bytes32) {
        address[5] memory toks = [address(e.usdc), address(e.usdt), address(e.cake), address(e.mid), address(e.xyz)];
        bytes memory acc = abi.encode(
            vault.owner(),
            vault.operator(),
            vault.guardian(),
            vault.twapWindow(),
            vault.maxSlippageBps(),
            vault.allowUncheckedRoutes(),
            vault.feeBps(),
            vault.feeRecipient(),
            vault.gasRefundCapPerTx(),
            vault.gasRefundCapPerDay(),
            vault.wrappedNative()
        );
        for (uint256 i; i < toks.length; ++i) {
            (uint128 a, uint128 b, bool x, bool y, bool z) = vault.tokenPolicy(toks[i]);
            acc = bytes.concat(acc, abi.encode(a, b, x, y, z));
        }
        address[5] memory routers = [address(e.r02), address(e.rClassic), address(e.r2), e.thief, e.stranger];
        for (uint256 i; i < routers.length; ++i) {
            (DiversifyVault.RouterKind k, address f) = vault.routerInfo(routers[i]);
            acc = bytes.concat(acc, abi.encode(k, f));
        }
        for (uint256 i; i < e.pools.length; ++i) {
            acc = bytes.concat(acc, abi.encode(vault.allowedPool(e.pools[i])));
        }
        address[4] memory dests = [e.destination, e.thief, e.stranger, e.operator];
        for (uint256 i; i < dests.length; ++i) {
            acc = bytes.concat(acc, abi.encode(vault.isDestination(dests[i])));
        }
        return keccak256(acc);
    }

    function _flag(string memory reason) internal {
        if (!violation) {
            violation = true;
            violationReason = reason;
        }
    }

    /*//////////////////////////////////////////////////////////////
                              OPERATOR ACTIONS
    //////////////////////////////////////////////////////////////*/

    function _route(uint256 which) internal view returns (address router, bytes memory path, bool legit) {
        which = which % 9;
        if (which == 0) return (address(e.r02), abi.encodePacked(e.usdc, e.fee, e.cake), true);
        if (which == 1) return (address(e.rClassic), abi.encodePacked(e.usdc, e.fee, e.cake), true);
        if (which == 2) return (address(e.r02), abi.encodePacked(e.usdt, e.fee, e.cake), true);
        if (which == 3) {
            return (address(e.r02), abi.encodePacked(e.usdc, uint24(500), e.mid, uint24(500), e.cake), true);
        }
        if (which == 4) return (address(e.r02), abi.encodePacked(e.usdc, e.fee, e.xyz), false); // unlisted output
        if (which == 5) return (address(e.r02), abi.encodePacked(e.cake, e.fee, e.usdc), false); // spends bought token
        if (which == 6) return (e.thief, abi.encodePacked(e.usdc, e.fee, e.cake), false); // unlisted router
        if (which == 7) return (address(e.r02), abi.encodePacked(e.usdc, e.fee, e.xyz, e.fee, e.cake), false); // unlisted hop
        return (address(e.r02), abi.encodePacked(e.usdc, uint24(500), e.cake), false); // same pair, pool not allowlisted
    }

    function swapV3(uint256 routeSeed, uint256 amountIn, uint256 minOutMode, uint256 minOutSeed) external {
        (address router, bytes memory path, bool legit) = _route(routeSeed);
        // A quarter of the swaps use exactly the per-trade cap so the daily cap is reached; some go above it.
        amountIn = amountIn % 4 == 0 ? e.capTrade : bound(amountIn, 1, (uint256(e.capTrade) * 12) / 10);

        uint256 floor;
        uint256 minOut;
        try vault.quoteV3(router, path, amountIn) returns (uint256, uint256 f) {
            floor = f;
        } catch {}
        if (minOutMode % 4 == 0) minOut = 0; // sandwich-friendly
        else if (minOutMode % 4 == 1) minOut = floor == 0 ? 0 : bound(minOutSeed, 0, floor - 1);
        else minOut = floor + bound(minOutSeed, 0, amountIn / 50); // at or above the guard

        address tokenIn = address(bytes20(path));
        uint256 day = block.timestamp / 1 days;
        vm.prank(e.operator);
        try vault.swapV3(router, path, amountIn, minOut) returns (uint256 out) {
            ++successfulSwaps;
            uint256 fee = (amountIn * vault.feeBps()) / 10_000;
            uint256 net = amountIn - fee;
            if (!legit) _flag("swap on a route the policy does not allow succeeded");
            if (vault.paused()) _flag("swap succeeded while paused");
            if (minOut < floor) _flag("swap succeeded with minOut below the TWAP floor");
            if (out < floor) _flag("swap output below the TWAP floor");
            if (amountIn > e.capTrade) _flag("per-trade cap exceeded");
            _spent[day][tokenIn] += amountIn;
            if (_spent[day][tokenIn] > e.capDay) _flag("per-day cap exceeded");
            allowedLoss += net > floor ? net - floor : 0;
        } catch {}
    }

    function swapV2(uint256 amountIn, uint256 minOut) external {
        address[] memory path = new address[](2);
        path[0] = address(e.usdc);
        path[1] = address(e.cake);
        vm.prank(e.operator);
        try vault.swapV2(address(e.r2), path, bound(amountIn, 1, e.capTrade), minOut) {
            _flag("V2 swap succeeded while allowUncheckedRoutes is off");
        } catch {}
    }

    function forward(uint256 toSeed, address fuzzTo, uint256 amount, uint256 tokenSeed) external {
        address[8] memory candidates =
            [e.owner, e.destination, e.thief, e.stranger, e.operator, fuzzTo, address(vault), address(e.r02)];
        address to = candidates[toSeed % candidates.length];
        _seenTargets.push(to);
        address token = [address(e.cake), address(e.usdc), address(e.usdt), address(e.mid)][tokenSeed % 4];
        amount = bound(amount, 0, MockERC20(token).balanceOf(address(vault)) + 1);
        vm.prank(e.operator);
        try vault.forward(token, amount, to) {
            ++successfulForwards;
            if (to != e.owner && to != e.destination) _flag("forward to a non-allowlisted address succeeded");
            if (token != address(e.cake)) _flag("forward of a token that is not a bought token succeeded");
            if (vault.paused()) _flag("forward succeeded while paused");
        } catch {}
    }

    function wrap(uint256 amount) external {
        amount = bound(amount, 0, address(vault).balance + 1);
        vm.prank(e.operator);
        try vault.wrapNative(amount) {
            if (vault.paused()) _flag("wrap succeeded while paused");
        } catch {}
    }

    /// @dev The operator (and anyone else) trying every owner-only function. None may work.
    function ownerCalls(uint256 which, bool asOperator) external {
        ++attemptedOwnerCalls;
        address caller = asOperator ? e.operator : e.stranger;
        DiversifyVault.TokenConfig[] memory cfgs = new DiversifyVault.TokenConfig[](1);
        cfgs[0] = DiversifyVault.TokenConfig(
            address(e.xyz), DiversifyVault.TokenPolicy(type(uint128).max, type(uint128).max, true, true, true)
        );
        address[] memory tokens = new address[](1);
        tokens[0] = address(e.usdc);

        address[] memory pools = new address[](1);
        pools[0] = e.pools[e.pools.length - 1];

        bytes[16] memory calls = [
            abi.encodeCall(vault.withdraw, (address(e.usdc), 1, caller)),
            abi.encodeCall(vault.withdrawNative, (1, caller)),
            abi.encodeCall(vault.withdrawAll, (tokens, caller)),
            abi.encodeCall(vault.setOperator, (caller)),
            abi.encodeCall(vault.setGuardian, (caller)),
            abi.encodeCall(vault.setTokenPolicies, (cfgs)),
            abi.encodeCall(vault.setRouter, (caller, DiversifyVault.RouterKind.V2)),
            abi.encodeCall(vault.setDestination, (caller, true)),
            abi.encodeCall(vault.setMaxSlippageBps, (10_000)),
            abi.encodeCall(vault.setTwapWindow, (60)),
            abi.encodeCall(vault.setAllowUncheckedRoutes, (true)),
            abi.encodeCall(vault.setGasRefundCaps, (1 ether, 1 ether)),
            abi.encodeCall(vault.unpause, ()),
            abi.encodeCall(vault.transferOwnership, (caller)),
            abi.encodeCall(vault.acceptOwnership, ()),
            abi.encodeCall(vault.setPools, (pools, true))
        ];
        vm.prank(caller);
        (bool ok,) = address(vault).call(calls[which % calls.length]);
        if (ok) _flag("owner-only function succeeded for a non-owner");
    }

    function operatorTriesPause() external {
        vm.prank(e.operator);
        try vault.pause() {
            _flag("operator paused the vault");
        } catch {}
    }

    /*//////////////////////////////////////////////////////////////
                         ENVIRONMENT: OWNER, PRICES, TIME
    //////////////////////////////////////////////////////////////*/

    function ownerSetsPause(bool paused_) external {
        if (paused_ == vault.paused()) return;
        vm.prank(e.owner);
        if (paused_) vault.pause();
        else vault.unpause();
    }

    /// @dev The routers' price moves: they pay between 90% and 103% of the input.
    function movePrice(uint256 rateBps) external {
        rateBps = bound(rateBps, 9_000, 10_300);
        e.r02.setRateBps(rateBps);
        e.rClassic.setRateBps(rateBps);
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 0, 8 hours)); // several calls per day, midnight is crossed now and then
    }
}

contract DiversifyVaultInvariantTest is VaultTestBase {
    VaultHandler internal handler;

    function setUp() public override {
        super.setUp();
        // A pool of the allowed pair at another fee tier that the owner never approved (the handler's route 8).
        MockV3Pool unlisted = _pool(address(usdc), address(cake), 500);
        address[] memory watched = new address[](7);
        watched[0] = address(poolUsdcCake);
        watched[1] = address(poolUsdtCake);
        watched[2] = address(poolUsdcMid);
        watched[3] = address(poolMidCake);
        watched[4] = address(poolUsdcFeeOut);
        watched[5] = address(poolUsdcXyz);
        watched[6] = address(unlisted);
        handler = new VaultHandler(
            VaultHandler.Env({
                vault: vault,
                owner: owner,
                operator: operator,
                destination: destination,
                thief: thief,
                stranger: stranger,
                usdc: usdc,
                cake: cake,
                mid: mid,
                xyz: xyz,
                usdt: usdt,
                r02: r02,
                rClassic: rClassic,
                r2: r2,
                fee: FEE,
                pools: watched,
                capTrade: CAP_TRADE,
                capDay: CAP_DAY
            })
        );

        // swapV3 is listed several times: it is the action that moves money, so it gets most of the calls.
        bytes4[] memory selectors = new bytes4[](12);
        selectors[9] = VaultHandler.swapV3.selector;
        selectors[10] = VaultHandler.swapV3.selector;
        selectors[11] = VaultHandler.swapV3.selector;
        selectors[0] = VaultHandler.swapV3.selector;
        selectors[1] = VaultHandler.swapV2.selector;
        selectors[2] = VaultHandler.forward.selector;
        selectors[3] = VaultHandler.wrap.selector;
        selectors[4] = VaultHandler.ownerCalls.selector;
        selectors[5] = VaultHandler.operatorTriesPause.selector;
        selectors[6] = VaultHandler.ownerSetsPause.selector;
        selectors[7] = VaultHandler.movePrice.selector;
        selectors[8] = VaultHandler.warp.selector;
        // Only the handler is fuzzed; its actions drive the vault and the mocks.
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev Nothing the operator does breaks policy: no forbidden route, cap, pause, owner function or forward worked.
    function invariant_noPolicyViolation() public view {
        assertFalse(handler.violation(), handler.violationReason());
    }

    /// @dev Tokens never reach an address other than the owner, a registered destination, or a swap counterparty.
    function invariant_noTokenReachesNonAllowlistedAddress() public view {
        address[7] memory tokens =
            [address(usdc), address(usdt), address(cake), address(mid), address(xyz), address(weth), address(feeOut)];
        address[] memory targets = handler.seenTargets();
        for (uint256 i; i < targets.length; ++i) {
            address t = targets[i];
            // The vault itself (self-forward) and the router are legitimate holders, as are owner and destination.
            if (t == owner || t == destination || t == address(vault)) continue;
            if (t == address(r02) || t == address(rClassic) || t == address(r2)) continue;
            for (uint256 k; k < tokens.length; ++k) {
                assertEq(MockERC20(tokens[k]).balanceOf(t), 0, "token leaked to a non-allowlisted address");
            }
        }
        // The usual suspects, always.
        address[5] memory suspects = [thief, stranger, operator, address(handler), address(this)];
        for (uint256 i; i < suspects.length; ++i) {
            for (uint256 k; k < tokens.length; ++k) {
                assertEq(MockERC20(tokens[k]).balanceOf(suspects[i]), 0, "token reached an outsider");
            }
        }
    }

    /// @dev Owner-side value (vault + owner + destinations) only falls by what the TWAP guard allows per swap.
    function invariant_valueOnlyLeavesThroughGuardedSwaps() public view {
        uint256 v0 = handler.initialValue();
        uint256 now_ = handler.ownerSideValue();
        uint256 lost = v0 > now_ ? v0 - now_ : 0;
        assertLe(lost, handler.allowedLoss(), "value left the vault outside guarded swaps");
    }

    /// @dev Policy, roles, caps, routers, destinations are exactly what the owner set.
    function invariant_policyUntouchedByOperator() public view {
        assertEq(handler.policyDigest(), handler.initialDigest());
    }

    function invariant_dailyCapNeverExceeded() public view {
        assertLe(vault.spentToday(address(usdc)), CAP_DAY);
        assertLe(vault.spentToday(address(usdt)), 3_000e6);
    }

    function invariant_noStandingApprovals() public view {
        address[3] memory routers = [address(r02), address(rClassic), address(r2)];
        for (uint256 i; i < routers.length; ++i) {
            assertEq(usdc.allowance(address(vault), routers[i]), 0);
            assertEq(usdt.allowance(address(vault), routers[i]), 0);
        }
    }

    function invariant_ownerStaysOwner() public view {
        assertEq(vault.owner(), owner);
        assertEq(vault.operator(), operator);
    }

    /// @dev Guards against a vacuous campaign: the handler's happy paths really succeed.
    function test_handler_reachesSuccessfulSwapsAndForwards() public {
        handler.swapV3(0, 100e18, 2, 0);
        handler.swapV3(3, 50e18, 2, 7);
        handler.forward(0, address(0), 1e18, 0); // to owner
        handler.forward(1, address(0), 1e18, 0); // to destination
        handler.forward(2, address(0), 1e18, 0); // to thief: must fail
        assertEq(handler.successfulSwaps(), 2);
        assertEq(handler.successfulForwards(), 2);
        assertFalse(handler.violation());
        assertGt(handler.allowedLoss(), 0);
        assertEq(cake.balanceOf(thief), 0);
    }
}
